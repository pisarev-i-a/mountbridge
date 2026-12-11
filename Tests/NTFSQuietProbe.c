#include <MFMount.h>
#include <stdio.h>
#include <errno.h>
static MFMountResult capture(MFChannelRef channel,const char *mount,const char *options,bool quiet) {
    (void)channel;(void)mount;(void)options;
    fprintf(stderr,"MOUNTBRIDGE_TEST_MFMOUNT_QUIET=%d\n",quiet);
    errno=EAGAIN;
    return MFMountResultUnexpectedFailure;
}
__attribute__((used)) static struct {const void *replacement;const void *original;} interpose
__attribute__((section("__DATA,__interpose"))) = {(const void *)capture,(const void *)MFMount};
