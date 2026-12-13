//
//  KSCrashMonitorAPI.c
//  KSCrash
//
//  Created by Karl Stenerud on 19.07.25.
//

#include "KSCrashMonitorAPI.h"

static void default_init(__unused KSCrash_ExceptionHandlerCallbacks *callbacks, __unused void *context) {}
static KSCrashMonitorFlag default_monitorFlags(__unused void *context) { return 0; }
static const char *default_monitorId(__unused void *context) { return KSCRASH_MONITOR_ID_UNSET; }
static KSCrashMonitorAPI g_defaultAPI = {
    .context = NULL,
    .init = default_init,
    .monitorId = default_monitorId,
    .monitorFlags = default_monitorFlags,
};

bool kscma_initAPI(KSCrashMonitorAPI *api)
{
    if (api != NULL && api->init == NULL) {
        *api = g_defaultAPI;
        return true;
    }
    return false;
}

bool kscma_hasRequiredCallbacks(const KSCrashMonitorAPI *api)
{
    if (api == NULL) {
        return false;
    }
#define KSCMA_CHECK_CALLBACK(name) \
    if (api->name == NULL) {       \
        return false;              \
    }
    KSCRASH_MONITOR_REQUIRED_CALLBACKS(KSCMA_CHECK_CALLBACK)
#undef KSCMA_CHECK_CALLBACK
    return true;
}
