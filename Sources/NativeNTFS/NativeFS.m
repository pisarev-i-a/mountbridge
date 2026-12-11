// SPDX-License-Identifier: GPL-3.0-or-later
#import "NativeFS.h"
#import "MountBridgeOwnNTFS-Swift.h"
#include <errno.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
static NSError *MBError(int code){return [NSError errorWithDomain:NSPOSIXErrorDomain code:code?:EIO userInfo:nil];}
static int readBlocksExact(FSBlockDeviceResource *r,void *buf,size_t len,uint64_t offset){
 uint8_t *dst=(uint8_t *)buf;
 size_t done=0;
 while(done<len){
  if(r.revoked){errno=EIO;return -1;}
  if(offset+done>(uint64_t)INT64_MAX){errno=EINVAL;return -1;}
  NSError *error=nil;
  size_t got=[r readInto:dst+done startingAt:(off_t)(offset+done) length:len-done error:&error];
  if(error || got==0 || got>len-done){errno=EIO;return -1;}
  done+=got;
 }
 return 0;
}
static int64_t resourceRead(void *ctx,void *buffer,int64_t length,int64_t offset){
 @autoreleasepool {
  FSBlockDeviceResource *r=(__bridge FSBlockDeviceResource *)ctx;
  uint64_t lblock=r.blockSize;
  uint64_t pblock=r.physicalBlockSize ? r.physicalBlockSize : lblock;
  if(!r || !lblock || lblock>65536 || (lblock&(lblock-1)) || !pblock || pblock>65536 || (pblock&(pblock-1)) || r.blockCount==0 || r.blockCount>(uint64_t)INT64_MAX/lblock || length<0 || offset<0 || (!buffer && length>0)){errno=EINVAL;return -1;}
  if(r.revoked){errno=EIO;return -1;}
  uint64_t size=lblock*r.blockCount;
  if((uint64_t)offset>size || (uint64_t)length>size-(uint64_t)offset){errno=EINVAL;return -1;}
  uint64_t align=MAX(pblock,lblock);
  int64_t total=0;
  while(total<length){
   uint64_t start=(uint64_t)offset+(uint64_t)total;
   uint64_t aligned=start-(start%align);
   size_t prefix=(size_t)(start-aligned), amount=(size_t)MIN((uint64_t)(length-total),(uint64_t)(1024*1024));
   size_t extent=((prefix+amount+(size_t)align-1)/(size_t)align)*(size_t)align;
   uint64_t maxAvail=size-aligned;
   if((uint64_t)extent>maxAvail){extent=(size_t)maxAvail;} /* 512e partial tail clamping */
   if(extent<prefix+amount || (extent%lblock)!=0){errno=EIO;return -1;}
   size_t allocSize=((extent+(size_t)align-1)/(size_t)align)*(size_t)align;
   void *scratch=NULL;
   if(posix_memalign(&scratch,(size_t)align,allocSize) || !scratch){errno=ENOMEM;return -1;}
   size_t tail=extent%(size_t)align, body=extent-tail;
   int rc=0;
   if(body>0) rc=readBlocksExact(r,scratch,body,aligned);
   if(rc==0 && tail>0) rc=readBlocksExact(r,(uint8_t *)scratch+body,tail,aligned+(uint64_t)body);
   if(rc!=0){free(scratch);errno=EIO;return -1;}
   memcpy((uint8_t *)buffer+total,(uint8_t *)scratch+prefix,amount);
   free(scratch);
   total+=(int64_t)amount;
  }
  return total;
 }
}
static MBOwnNTFS *openResource(FSBlockDeviceResource *r, NSError **error){
 if(!r.blockSize || r.blockCount>INT64_MAX/r.blockSize){if(error)*error=MBError(EINVAL);return nil;}
 return [[MBOwnNTFS alloc] initWithSize:r.blockSize*r.blockCount error:error reader:^NSData *(uint64_t offset,NSInteger length){
  if(offset>INT64_MAX || length<0 || length>4*1024*1024)return nil;
  NSMutableData *data=[NSMutableData dataWithLength:(NSUInteger)length];
  return resourceRead((__bridge void *)r,data.mutableBytes,length,(int64_t)offset)==length ? data : nil;
 }];
}
static NSUUID *volumeUUID(FSBlockDeviceResource *r){
 // Stable identifier derived from NTFS serial; independent of BSD device numbers.
 uint8_t boot[512]={0};if(resourceRead((__bridge void *)r,boot,512,0)!=512)return nil;
 if(memcmp(boot+3,"NTFS    ",8))return nil;
 uuid_t uuid={0x44,0x50,0x4e,0x54,0x46,0x53,0x50,0x00,0x80,0,0,0,0,0,0,0};
 memcpy(uuid,boot+72,6);memcpy(uuid+9,boot+78,2);
 return [[NSUUID alloc]initWithUUIDBytes:uuid];
}
@interface MBItem : FSItem
@property uint64_t reference;
@end
@implementation MBItem
@end
@interface MBVolume : FSVolume <FSVolumeOperations,FSVolumeReadWriteOperations>
@property(strong) FSBlockDeviceResource *resource;
@property(strong) MBOwnNTFS *engine;
@property(weak) FSUnaryFileSystem *owner;
@property(strong) dispatch_queue_t queue;
@property(strong) NSMutableDictionary<NSNumber *,MBItem *> *items;
- (instancetype)initWithResource:(FSBlockDeviceResource *)resource engine:(MBOwnNTFS *)engine uuid:(NSUUID *)uuid;
- (void)closeEngine:(void (^)(NSError *))reply;
- (FSItemAttributes *)attributes:(uint64_t)reference error:(NSError **)error;
@end
@implementation MBVolume
- (instancetype)initWithResource:(FSBlockDeviceResource *)r engine:(MBOwnNTFS *)engine uuid:(NSUUID *)uuid {
 self=[super initWithVolumeID:[[FSVolumeIdentifier alloc]initWithUUID:uuid] volumeName:[[FSFileName alloc]initWithString:engine.label]];
 if(self){_resource=r;_engine=engine;_queue=dispatch_queue_create("local.mountbridge.native.volume",DISPATCH_QUEUE_SERIAL);_items=[NSMutableDictionary dictionary];}return self;
}
- (NSInteger)maximumLinkCount{return 65535;}
- (NSInteger)maximumNameLength{return 255;}
- (BOOL)restrictsOwnershipChanges{return YES;}
- (BOOL)truncatesLongNames{return NO;}
- (NSInteger)maximumFileSizeInBits{return 63;}
- (NSInteger)maximumXattrSize{return 0;}
- (FSVolumeSupportedCapabilities *)supportedVolumeCapabilities {
 FSVolumeSupportedCapabilities *c=[FSVolumeSupportedCapabilities new];c.supports64BitObjectIDs=YES;c.supportsPersistentObjectIDs=YES;c.supportsSparseFiles=YES;c.doesNotSupportSettingFilePermissions=YES;c.doesNotSupportVolumeSizes=YES;return c;
}
- (FSStatFSResult *)volumeStatistics {
 __block FSBlockDeviceResource *res=nil;
 dispatch_sync(self.queue,^{res=self.resource;});
 FSStatFSResult *s=[[FSStatFSResult alloc]initWithFileSystemTypeName:@"mbntfsown"];
 if(res && res.blockSize>0){s.blockSize=(NSInteger)res.blockSize;s.totalBytes=res.blockCount*res.blockSize;}
 else{s.blockSize=4096;s.totalBytes=0;}
 s.ioSize=65536;return s;
}
- (MBItem *)item:(uint64_t)reference {
 NSNumber *key=@(reference);MBItem *item=self.items[key];if(!item){item=[MBItem new];item.reference=reference;self.items[key]=item;}return item;
}
- (FSItemAttributes *)attributes:(uint64_t)reference error:(NSError **)error {
 if(!self.engine){if(error)*error=MBError(ENXIO);return nil;}
 NSDictionary *a=[self.engine attributesForReference:reference error:error];if(!a)return nil;
 uint64_t itemID=[a[@"id"] unsignedLongLongValue];BOOL directory=[a[@"directory"] boolValue];
 FSItemAttributes *out=[FSItemAttributes new];out.fileID=itemID==5?FSItemIDRootDirectory:itemID;out.type=directory?FSItemTypeDirectory:FSItemTypeFile;
 out.size=[a[@"size"] unsignedLongLongValue];out.mode=directory?0555:0444;out.uid=getuid();out.gid=getgid();out.linkCount=[a[@"links"] unsignedIntValue];return out;
}
- (void)mountWithOptions:(FSTaskOptions *)options replyHandler:(void (^)(NSError *))reply {reply(self.engine?nil:MBError(ENXIO));}
- (void)activateWithOptions:(FSTaskOptions *)options replyHandler:(void (^)(FSItem *,NSError *))reply {dispatch_async(self.queue,^{if(self.engine)self.owner.containerStatus=FSContainerStatus.active;reply(self.engine?[self item:5]:nil,self.engine?nil:MBError(ENXIO));});}
- (void)closeEngine:(void (^)(NSError *))reply {dispatch_async(self.queue,^{self.engine=nil;self.resource=nil;[self.items removeAllObjects];self.owner.containerStatus=[FSContainerStatus notReadyWithStatus:MBError(ENXIO)];reply(nil);});}
- (void)unmountWithReplyHandler:(void (^)(void))reply {[self closeEngine:^(NSError *error){reply();}];}
- (void)deactivateWithOptions:(FSDeactivateOptions)options replyHandler:(void (^)(NSError *))reply {dispatch_async(self.queue,^{if(self.engine)self.owner.containerStatus=FSContainerStatus.ready;reply(nil);});}
- (void)synchronizeWithFlags:(FSSyncFlags)flags replyHandler:(void (^)(NSError *))reply {dispatch_async(self.queue,^{reply(nil);});}
- (void)getAttributes:(FSItemGetAttributesRequest *)request ofItem:(FSItem *)item replyHandler:(void (^)(FSItemAttributes *,NSError *))reply {
 dispatch_async(self.queue,^{
  if(![item isKindOfClass:MBItem.class]){reply(nil,MBError(EINVAL));return;}
  NSError *e=nil;FSItemAttributes *a=[self attributes:((MBItem *)item).reference error:&e];reply(a,e);
 });
}
- (void)lookupItemNamed:(FSFileName *)name inDirectory:(FSItem *)directory replyHandler:(void (^)(FSItem *,FSFileName *,NSError *))reply {
 dispatch_async(self.queue,^{NSString *text=name.string;
  if(!self.engine || ![directory isKindOfClass:MBItem.class] || !text || !text.length || [text rangeOfString:@"\0"].location!=NSNotFound){reply(nil,nil,MBError(EINVAL));return;}
  NSError *error=nil;NSDictionary *found=[self.engine lookupInDirectory:((MBItem *)directory).reference name:text error:&error];
  if(!found){reply(nil,nil,error);return;}
  reply([self item:[found[@"reference"] unsignedLongLongValue]],[[FSFileName alloc]initWithString:found[@"name"]],nil);
 });
}
- (void)reclaimItem:(FSItem *)item replyHandler:(void (^)(NSError *))reply {
 dispatch_async(self.queue,^{
  if([item isKindOfClass:MBItem.class]){
   NSNumber *key=@(((MBItem *)item).reference);
   if(self.items[key]==item)[self.items removeObjectForKey:key];
  }
  reply(nil);
 });
}
- (void)readFromFile:(FSItem *)item offset:(off_t)offset length:(size_t)length intoBuffer:(FSMutableFileDataBuffer *)buffer replyHandler:(void (^)(size_t,NSError *))reply {
 dispatch_async(self.queue,^{
  if(!self.engine || ![item isKindOfClass:MBItem.class] || offset<0 || length>INT64_MAX){reply(0,MBError(EINVAL));return;}
  NSError *error=nil;NSData *data=[self.engine readReference:((MBItem *)item).reference offset:(uint64_t)offset length:MIN(MIN(length,buffer.length),4*1024*1024) error:&error];
  if(data.length)memcpy(buffer.mutableBytes,data.bytes,data.length);reply(data.length,error);
 });
}

- (void)enumerateDirectory:(FSItem *)directory startingAtCookie:(FSDirectoryCookie)cookie verifier:(FSDirectoryVerifier)verifier providingAttributes:(FSItemGetAttributesRequest *)attributes usingPacker:(FSDirectoryEntryPacker *)packer replyHandler:(void (^)(FSDirectoryVerifier,NSError *))reply {
 dispatch_async(self.queue,^{
  if(!self.engine || ![directory isKindOfClass:MBItem.class] || cookie>INT64_MAX){reply(1,MBError(EINVAL));return;}
  if(verifier!=0 && verifier!=1){reply(1,MBError(ESTALE));return;}
  NSError *error=nil;NSArray<NSDictionary *> *entries=[self.engine entriesForReference:((MBItem *)directory).reference error:&error];
  if(!entries){reply(1,error);return;}
  if(cookie>entries.count){reply(1,MBError(EINVAL));return;}
  for(NSUInteger i=(NSUInteger)cookie;i<entries.count;i++){
   NSDictionary *entry=entries[i];uint64_t ref=[entry[@"reference"] unsignedLongLongValue];
   NSError *attrError=nil;
   FSItemAttributes *attrs=attributes?[self attributes:ref error:&attrError]:nil;
   if(attrError){
    if([attrError.domain isEqualToString:NSPOSIXErrorDomain] && (attrError.code==ENOTSUP || attrError.code==EOPNOTSUPP)){
     // Skip individual unsupported entries (e.g., reparse points) instead of failing the whole directory.
     continue;
    }
    reply(1,attrError);return;
   }
   uint64_t itemID=ref & UINT64_C(0x0000ffffffffffff);
   BOOL packed=[packer packEntryWithName:[[FSFileName alloc]initWithString:entry[@"name"]] itemType:[entry[@"directory"] boolValue]?FSItemTypeDirectory:FSItemTypeFile itemID:itemID==5?FSItemIDRootDirectory:itemID nextCookie:(FSDirectoryCookie)(i+1) attributes:attrs];
   if(!packed)break;
  }
  reply(1,nil);
 });
}

// All mutation entry points fail closed; there is no block-device write callback.
- (void)setAttributes:(FSItemSetAttributesRequest *)a onItem:(FSItem *)i replyHandler:(void (^)(FSItemAttributes *,NSError *))r {r(nil,MBError(EROFS));}
- (void)readSymbolicLink:(FSItem *)i replyHandler:(void (^)(FSFileName *,NSError *))r {r(nil,MBError(ENOTSUP));}
- (void)createItemNamed:(FSFileName *)n type:(FSItemType)t inDirectory:(FSItem *)d attributes:(FSItemSetAttributesRequest *)a replyHandler:(void (^)(FSItem *,FSFileName *,NSError *))r {r(nil,nil,MBError(EROFS));}
- (void)createSymbolicLinkNamed:(FSFileName *)n inDirectory:(FSItem *)d attributes:(FSItemSetAttributesRequest *)a linkContents:(FSFileName *)c replyHandler:(void (^)(FSItem *,FSFileName *,NSError *))r {r(nil,nil,MBError(EROFS));}
- (void)createLinkToItem:(FSItem *)i named:(FSFileName *)n inDirectory:(FSItem *)d replyHandler:(void (^)(FSFileName *,NSError *))r {r(nil,MBError(EROFS));}
- (void)removeItem:(FSItem *)i named:(FSFileName *)n fromDirectory:(FSItem *)d replyHandler:(void (^)(NSError *))r {r(MBError(EROFS));}
- (void)renameItem:(FSItem *)i inDirectory:(FSItem *)s named:(FSFileName *)n toNewName:(FSFileName *)nn inDirectory:(FSItem *)d overItem:(FSItem *)o replyHandler:(void (^)(FSFileName *,NSError *))r {r(nil,MBError(EROFS));}
- (void)writeContents:(NSData *)c toFile:(FSItem *)f atOffset:(off_t)o replyHandler:(void (^)(size_t,NSError *))r {r(0,MBError(EROFS));}
@end

@interface MBNativeFileSystem ()
@property(strong) MBVolume *loaded;
@property(strong) dispatch_queue_t queue;
@end
@implementation MBNativeFileSystem
- (instancetype)init {self=[super init];if(self)_queue=dispatch_queue_create("local.mountbridge.native.loader",DISPATCH_QUEUE_SERIAL);return self;}
- (void)probeResource:(FSResource *)resource replyHandler:(void (^)(FSProbeResult *,NSError *))reply {
 dispatch_async(self.queue,^{
  if(![resource isKindOfClass:FSBlockDeviceResource.class]){reply(FSProbeResult.notRecognizedProbeResult,nil);return;}
  FSBlockDeviceResource *block=(FSBlockDeviceResource *)resource;NSUUID *uuid=volumeUUID(block);
  if(!uuid){reply(FSProbeResult.notRecognizedProbeResult,nil);return;}
  NSError *error=nil;MBOwnNTFS *v=openResource(block,&error);if(!v){reply(nil,error);return;}
  NSString *name=v.label;
  reply([FSProbeResult usableButLimitedProbeResultWithName:name containerID:[[FSContainerIdentifier alloc]initWithUUID:uuid]],nil);
 });
}
- (void)loadResource:(FSResource *)resource options:(FSTaskOptions *)options replyHandler:(void (^)(FSVolume *,NSError *))reply {
 dispatch_async(self.queue,^{
  // Experimental module accepts only an explicitly read-only load.
  if(![options.taskOptions containsObject:@"--rdonly"]){reply(nil,MBError(EROFS));return;}
  if(self.loaded || ![resource isKindOfClass:FSBlockDeviceResource.class]){reply(nil,MBError(EBUSY));return;}
  FSBlockDeviceResource *block=(FSBlockDeviceResource *)resource;NSUUID *uuid=volumeUUID(block);
  if(!uuid){reply(nil,MBError(EINVAL));return;}
  NSError *error=nil;MBOwnNTFS *v=openResource(block,&error);if(!v){reply(nil,error);return;}
  self.loaded=[[MBVolume alloc]initWithResource:block engine:v uuid:uuid];self.loaded.owner=self;self.containerStatus=FSContainerStatus.ready;reply(self.loaded,nil);
 });
}
- (void)unloadResource:(FSResource *)resource options:(FSTaskOptions *)options replyHandler:(void (^)(NSError *))reply {
 dispatch_async(self.queue,^{MBVolume *volume=self.loaded;self.loaded=nil;if(volume)[volume closeEngine:reply];else reply(nil);});
}
- (NSProgress *)startCheckWithTask:(FSTask *)task options:(FSTaskOptions *)options error:(NSError **)error {
 // Check/repair isn't implemented; do not claim that a dirty disk was repaired.
 if(error)*error=MBError(ENOTSUP);return nil;
}
- (NSProgress *)startFormatWithTask:(FSTask *)task options:(FSTaskOptions *)options error:(NSError **)error {if(error)*error=MBError(ENOTSUP);return nil;}
@end
