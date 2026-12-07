// camfix: give the A10X iPad Pros (iPad7,1-4 = J120/J121/J207/J208) the iPad 7 (J171/J172) row of
// AVFCapture's AVGestalt device-feature table. iOS 18 AVFCapture has no J12x/J20x row, so CameraUI's
// CAMCaptureCapabilities reports no rear camera (AVGQRearFacingCameraCapability). Data-only:
// rewrites the table's group-name pointer "J171-J172" -> "J120-J121-J207-J208-J171-J172".
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach/mach.h>
#include <string.h>
#define LOG_ERR 3
#define LOG_NOTICE 5
// iOS libSystem exports plain _syslog; the macOS SDK header renames it to _syslog$DARWIN_EXTSN (absent on iOS)
extern void syslog(int, const char *, ...) __asm("_syslog");
#include <stdint.h>

static const char kNewGroup[] = "J120-J121-J207-J208-J171-J172";
static int done;

static void patch_image(const struct mach_header *mh, intptr_t slide) {
    if (done) return;
    const struct mach_header_64 *h = (const struct mach_header_64 *)mh;
    unsigned long csz = 0, dsz = 0;
    char *cs = (char *)getsectiondata(h, "__TEXT", "__cstring", &csz);
    uint64_t *dc = (uint64_t *)getsectiondata(h, "__DATA_CONST", "__const", &dsz);
    if (!cs || !dc) return;
    // is this AVFCapture? look for the exact string "J171-J172"
    const char *target = NULL;
    for (unsigned long i = 1; i + 10 <= csz; i++) {
        if (cs[i-1] == 0 && memcmp(cs + i, "J171-J172", 10) == 0) { target = cs + i; break; }
    }
    if (!target) return;
    int n = 0;
    for (unsigned long j = 0; j < dsz / 8; j++) {
        if (dc[j] == (uint64_t)(uintptr_t)target) {
            vm_address_t page = (vm_address_t)&dc[j] & ~(vm_address_t)(vm_page_size - 1);
            kern_return_t kr = vm_protect(mach_task_self(), page, vm_page_size, 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            if (kr != KERN_SUCCESS) { syslog(LOG_ERR, "camfix: vm_protect failed %d", kr); continue; }
            dc[j] = (uint64_t)(uintptr_t)kNewGroup;
            vm_protect(mach_task_self(), page, vm_page_size, 0, VM_PROT_READ);
            n++;
        }
    }
    done = 1;
    syslog(LOG_NOTICE, "camfix: patched %d AVGestalt group pointer(s) J171-J172 -> %s", n, kNewGroup);
}

__attribute__((constructor)) static void camfix_init(void) {
    _dyld_register_func_for_add_image(patch_image);
}
