//
//  KSCrashMonitorAPI.c
//  KSCrash
//
//  Created by Karl Stenerud on 19.07.25.
//

#include "KSCrashMonitorAPI.h"

#include <string.h>

bool kscma_hasUsableId(const KSCrashMonitorAPI *api)
{
    if (api == NULL || api->monitorId == NULL || api->monitorId[0] == '\0') {
        return false;
    }
    // Lookups compare whole ids, so an id an entry cannot hold whole would never be found.
    return strnlen(api->monitorId, KSCRASH_MONITOR_ID_MAX_LENGTH) < KSCRASH_MONITOR_ID_MAX_LENGTH;
}
