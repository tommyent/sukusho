// Loaded into windowless harnesses that host app views (DYLD_INSERT_LIBRARIES).
// Any keychain or permission call ends the process before it reaches the
// keychain, so a hosted view that touches one can never prompt the user or
// read a credential (2026-10-09: two keychain prompts from an unguarded run).
// Exit status 7 means the view touched one and must be reviewed from source.
// It also moves the per-user temporary folder to $HARNESS_TEMP_DIR, which CFFIXED_USER_HOME doesn't move and TMPDIR
// doesn't either: Sukusho clears its clipboard edit copies there, and so would delete those of the copy the owner is
// running (2026-12-09). Without HARNESS_TEMP_DIR the process ends at its first look, with status 7.
#include <ApplicationServices/ApplicationServices.h>
#include <CoreGraphics/CoreGraphics.h>
#include <Security/Security.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define DYLD_INTERPOSE(replacement, replacee) \
    __attribute__((used)) static struct { const void *a; const void *b; } interpose_##replacee \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)&replacement, (const void *)&replacee };

static void blocked(const char *call) {
    fprintf(stderr, "GUARD: blocked %s: this view touches the keychain or a permission API\n", call);
    fflush(stderr);
    _exit(7);
}

static OSStatus g_copy(CFDictionaryRef q, CFTypeRef *r) { blocked("SecItemCopyMatching"); return errSecInteractionNotAllowed; }
static OSStatus g_add(CFDictionaryRef a, CFTypeRef *r) { blocked("SecItemAdd"); return errSecInteractionNotAllowed; }
static OSStatus g_update(CFDictionaryRef q, CFDictionaryRef a) { blocked("SecItemUpdate"); return errSecInteractionNotAllowed; }
static OSStatus g_delete(CFDictionaryRef q) { blocked("SecItemDelete"); return errSecInteractionNotAllowed; }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static OSStatus g_find(CFTypeRef k, UInt32 sl, const char *s, UInt32 al, const char *a, UInt32 *pl, void **pd, SecKeychainItemRef *i) {
    blocked("SecKeychainFindGenericPassword"); return errSecInteractionNotAllowed;
}
DYLD_INTERPOSE(g_find, SecKeychainFindGenericPassword)
#pragma clang diagnostic pop
static bool g_request(void) { blocked("CGRequestScreenCaptureAccess"); return false; }
static bool g_preflight(void) { blocked("CGPreflightScreenCaptureAccess"); return false; }
static Boolean g_trusted(CFDictionaryRef o) { blocked("AXIsProcessTrustedWithOptions"); return false; }

DYLD_INTERPOSE(g_copy, SecItemCopyMatching)
DYLD_INTERPOSE(g_add, SecItemAdd)
DYLD_INTERPOSE(g_update, SecItemUpdate)
DYLD_INTERPOSE(g_delete, SecItemDelete)
DYLD_INTERPOSE(g_request, CGRequestScreenCaptureAccess)
DYLD_INTERPOSE(g_preflight, CGPreflightScreenCaptureAccess)
DYLD_INTERPOSE(g_trusted, AXIsProcessTrustedWithOptions)

static size_t g_confstr(int name, char *buf, size_t len) {
    if (name != _CS_DARWIN_USER_TEMP_DIR) return confstr(name, buf, len);
    const char *dir = getenv("HARNESS_TEMP_DIR");
    if (!dir || !*dir) {
        fprintf(stderr, "GUARD: no HARNESS_TEMP_DIR: the temporary folder would be the owner's\n");
        fflush(stderr);
        _exit(7);
    }
    if (buf && len > 0) { strncpy(buf, dir, len - 1); buf[len - 1] = 0; }
    return strlen(dir) + 1;
}
DYLD_INTERPOSE(g_confstr, confstr)
