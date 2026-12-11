// SPDX-License-Identifier: GPL-3.0-or-later
/* Builds damaged NTFS fixtures on disposable image files.
 * Test-only: refuses /dev paths, so it can never touch a real disk.
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ntfs-3g/types.h>
#include <ntfs-3g/volume.h>
#include <ntfs-3g/logfile.h>
#include <ntfs-3g/layout.h>
#include <ntfs-3g/endians.h>
#include <ntfs-3g/attrib.h>
#include <ntfs-3g/inode.h>
#include <ntfs-3g/dir.h>
#include <ntfs-3g/mst.h>
#include <ntfs-3g/unistr.h>

static ntfs_volume *vol;
static ntfs_inode *log_ni;
static ntfs_attr *log_na;

static void die(const char *what) { perror(what);exit(1); }
static void open_volume(const char *image,int writable) {
 if(!strncmp(image,"/dev/",5)) {fprintf(stderr,"fixture refuses devices\n");exit(2);}
 vol=ntfs_mount(image,writable ? NTFS_MNT_FORENSIC : NTFS_MNT_RDONLY);
 if(!vol) die("ntfs_mount");
}
static void open_log(void) {
 log_ni=ntfs_inode_open(vol,FILE_LogFile);
 log_na=log_ni ? ntfs_attr_open(log_ni,AT_DATA,AT_UNNAMED,0) : NULL;
 if(!log_na) die("open $LogFile");
}
static void close_volume(void) {
 if(log_na) ntfs_attr_close(log_na);
 if(log_ni && ntfs_inode_close(log_ni)) die("close $LogFile");
 if(ntfs_umount(vol,FALSE)) die("ntfs_umount");
}
static void write_log(s64 pos,s64 count,const void *buf) { if(ntfs_attr_pwrite(log_na,pos,count,buf)!=count) die("write $LogFile"); }

/* Random bytes everywhere; no candidate restart position carries a magic. */
static void garbage(unsigned seed,s64 from) {
 srandom(seed);
 u8 *buf=malloc(65536);if(!buf) die("malloc");
 for(s64 pos=from;pos<log_na->data_size;pos+=65536) {
  s64 count=log_na->data_size-pos<65536 ? log_na->data_size-pos : 65536;
  for(s64 i=0;i<count;i++) buf[i]=(u8)random();
  write_log(pos,count,buf);
 }
 free(buf);
 for(s64 pos=from ? from : 0;pos<log_na->data_size;pos=pos ? pos<<1 : 512) write_log(pos,4,"JUNK");
}

/* A structurally valid Windows restart page (version major.minor). */
static void restart_page(u8 *page,int major,int minor,int clean) {
 memset(page,0,4096);
 RESTART_PAGE_HEADER *rp=(RESTART_PAGE_HEADER*)page;
 rp->magic=magic_RSTR;rp->usa_ofs=cpu_to_le16(30);rp->usa_count=cpu_to_le16(9);
 rp->system_page_size=cpu_to_le32(4096);rp->log_page_size=cpu_to_le32(4096);
 rp->restart_area_offset=cpu_to_le16(48);rp->major_ver=cpu_to_sle16(major);rp->minor_ver=cpu_to_sle16(minor);
 *(le16*)(page+30)=cpu_to_le16(1);
 RESTART_AREA *ra=(RESTART_AREA*)(page+48);
 ra->current_lsn=cpu_to_sle64(0x10000);ra->log_clients=cpu_to_le16(1);
 ra->client_free_list=LOGFILE_NO_CLIENT;
 ra->client_in_use_list=cpu_to_le16(0);
 ra->flags=clean ? RESTART_VOLUME_IS_CLEAN : 0;
 s64 size=log_na->data_size;u32 bits=0;for(u64 s=(u64)size;s;s>>=1) bits++;
 ra->seq_number_bits=cpu_to_le32(67-bits);
 ra->client_array_offset=cpu_to_le16(48);
 ra->restart_area_length=cpu_to_le16(48+sizeof(LOG_CLIENT_RECORD));
 ra->file_size=cpu_to_sle64(size);
 ra->log_record_header_length=cpu_to_le16(48);ra->log_page_data_offset=cpu_to_le16(64);
 ra->restart_log_open_count=cpu_to_le32(1);
 LOG_CLIENT_RECORD *cr=(LOG_CLIENT_RECORD*)(page+48+48);
 cr->client_restart_lsn=cpu_to_sle64(0x10000);
 cr->prev_client=LOGFILE_NO_CLIENT;cr->next_client=LOGFILE_NO_CLIENT;
 cr->client_name_length=cpu_to_le32(8);
 const char *name="NTFS";for(int i=0;i<4;i++) cr->client_name[i]=cpu_to_le16(name[i]);
 if(ntfs_mst_pre_write_fixup((NTFS_RECORD*)page,4096)) die("fixup");
}

static void put_file(const char *name,long size,unsigned seed) {
 ntfs_inode *root=ntfs_inode_open(vol,FILE_root);if(!root) die("root");
 ntfschar *uname=NULL;int len=ntfs_mbstoucs(name,&uname);if(len<0) die("name");
 ntfs_inode *ni=ntfs_create(root,const_cpu_to_le32(0),uname,(u8)len,S_IFREG);if(!ni) die("create");
 ntfs_attr *na=ntfs_attr_open(ni,AT_DATA,AT_UNNAMED,0);if(!na) die("data");
 u8 *buf=malloc((size_t)size);if(!buf) die("malloc");
 if(!strcmp(name,"hiberfil.sys")) {memset(buf,0,(size_t)size);memcpy(buf,"HIBR",4);}
 else {srandom(seed);for(long i=0;i<size;i++) buf[i]=(u8)random();}
 if(ntfs_attr_pwrite(na,0,size,buf)!=size) die("write file");
 free(buf);free(uname);ntfs_attr_close(na);
 if(ntfs_inode_close(ni) || ntfs_inode_close(root)) die("close file");
}

static void cat_file(const char *name) {
 ntfs_inode *ni=ntfs_pathname_to_inode(vol,NULL,name);if(!ni) die("lookup");
 ntfs_attr *na=ntfs_attr_open(ni,AT_DATA,AT_UNNAMED,0);if(!na) die("data");
 u8 buf[65536];
 for(s64 pos=0;pos<na->data_size;) {
  s64 n=ntfs_attr_pread(na,pos,na->data_size-pos<(s64)sizeof buf ? na->data_size-pos : (s64)sizeof buf,buf);
  if(n<=0) die("read file");
  fwrite(buf,1,(size_t)n,stdout);pos+=n;
 }
 ntfs_attr_close(na);if(ntfs_inode_close(ni)) die("close");
}

/* Byte ranges the journal reset may legitimately change. */
static void ranges(void) {
 if(ntfs_attr_map_whole_runlist(log_na)) die("runlist");
 printf("{\"cluster\":%u,\"log_size\":%lld,\"runs\":[",vol->cluster_size,(long long)log_na->data_size);
 int first=1;
 for(runlist_element *rl=log_na->rl;rl && rl->length;rl++) if(rl->lcn>=0) {
  printf("%s[%lld,%lld]",first ? "" : ",",(long long)rl->lcn*vol->cluster_size,(long long)rl->length*vol->cluster_size);first=0;
 }
 long long rec=(long long)FILE_LogFile*vol->mft_record_size;
 printf("],\"records\":[[%lld,%u],[%lld,%u]]}\n",(long long)vol->mft_lcn*vol->cluster_size+rec,vol->mft_record_size,
        (long long)vol->mftmirr_lcn*vol->cluster_size+rec,vol->mft_record_size);
}

static void put_dos_hardlink(const char *long_name, const char *dos_name, const char *other_name) {
 ntfs_inode *root=ntfs_inode_open(vol,FILE_root);if(!root) die("root");
 ntfschar *u_long=NULL,*u_other=NULL;
 int l_long=ntfs_mbstoucs(long_name,&u_long);if(l_long<=0) die("long name");
 int l_other=ntfs_mbstoucs(other_name,&u_other);if(l_other<=0) die("other name");
 ntfs_inode *ni=ntfs_create(root,const_cpu_to_le32(0),u_long,(u8)l_long,S_IFREG);if(!ni) die("create");
 ntfs_attr *na=ntfs_attr_open(ni,AT_DATA,AT_UNNAMED,0);if(!na) die("data");
 const char *payload="dos-hardlink-survivor";
 s64 plen=(s64)strlen(payload);
 if(ntfs_attr_pwrite(na,0,plen,payload)!=plen) die("write dos-hardlink");
 ntfs_attr_close(na);
 if(ntfs_set_ntfs_dos_name(ni,root,dos_name,strlen(dos_name),0)!=0) die("set dos name");
 if(ntfs_link(ni,root,u_other,(u8)l_other)!=0) die("link other");
 free(u_long);free(u_other);
 if(ntfs_inode_close(ni) || ntfs_inode_close(root)) die("close dos-hardlink");
}

int main(int argc,char **argv) {
 if(argc<3) {fprintf(stderr,"usage: ntfs-fixture COMMAND IMAGE [ARGS]\n");return 2;}
 const char *cmd=argv[1],*image=argv[2];
 if((!strcmp(cmd,"restart") && argc!=6) || (!strcmp(cmd,"put") && argc!=6) || (!strcmp(cmd,"cat") && argc!=4) || (!strcmp(cmd,"dos-hardlink") && argc!=6)) {fprintf(stderr,"bad arguments\n");return 2;}
 int writable=strcmp(cmd,"cat") && strcmp(cmd,"ranges");
 open_volume(image,writable);
 if(!strcmp(cmd,"garbage")) {open_log();garbage(argc>3 ? (unsigned)atoi(argv[3]) : 1,0);}
 else if(!strcmp(cmd,"corrupt-restart")) {open_log();garbage(7,0);write_log(0,4,"RSTR");}
 else if(!strcmp(cmd,"restart")) {
  /* restart MAJOR MINOR clean|dirty: two restart pages, then garbage log records */
  open_log();u8 page[4096];
  garbage(9,8192);
  restart_page(page,atoi(argv[3]),atoi(argv[4]),!strcmp(argv[5],"clean"));
  write_log(0,4096,page);
  restart_page(page,atoi(argv[3]),atoi(argv[4]),!strcmp(argv[5],"clean"));
  write_log(4096,4096,page);
 }
 else if(!strcmp(cmd,"dirty")) {if(ntfs_volume_write_flags(vol,vol->flags|VOLUME_IS_DIRTY)) die("flags");}
 else if(!strcmp(cmd,"hiber")) put_file("hiberfil.sys",4096,0);
 else if(!strcmp(cmd,"put")) put_file(argv[3],atol(argv[4]),(unsigned)atoi(argv[5]));
 else if(!strcmp(cmd,"dos-hardlink")) put_dos_hardlink(argv[3],argv[4],argv[5]);
 else if(!strcmp(cmd,"cat")) cat_file(argv[3]);
 else if(!strcmp(cmd,"ranges")) {open_log();ranges();}
 else {fprintf(stderr,"unknown command\n");return 2;}
 close_volume();
 return 0;
}
