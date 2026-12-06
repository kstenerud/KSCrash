//
//  KSCrashMonitorHelper.h
//
//  Created by Gleb Linnik on 03.06.2024.
//
//  Copyright (c) 2012 Karl Stenerud. All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall remain in place
// in this source code.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.
//

#ifndef KSCrashMonitorHelper_h
#define KSCrashMonitorHelper_h

#include <unistd.h>

#include "KSCrashMonitor.h"
#include "KSCrashNamespace.h"
#include "KSDebug.h"

#ifdef __cplusplus
extern "C" {
#endif

/** Where a crash monitor's OS-level handler stands. This is the handler, not the monitor: a
 *  handler stays in place while its monitor is not running, and passes on what reaches it.
 */
typedef enum {
    KSCM_HandlerNotSet = 0,  // The handler has never been put in place
    KSCM_HandlerSet,         // The handler is in place
    KSCM_HandlerRestored,    // The handler took itself out, to hand an event to the one before it
    KSCM_HandlerFailed,      // The handler could not be put in place (and is not tried again)
} KSCM_HandlerState;

static inline void __attribute__((noreturn)) kscm_exit(int code, bool requiresAsyncSafety)
{
    if (requiresAsyncSafety) {
        _exit(code);
    } else {
        exit(code);
    }
}

/** Stamps an event with the monitor it came from. A monitor calls this on the context that
 *  `notify` handed it, before filling in the rest.
 *
 *  The id and flags written are the system's own copy for the monitor registered under
 *  `monitorId`, not anything read from the monitor's table. When no monitor is registered under
 *  that id, the event carries the id as given and no flags.
 *
 *  Safe inside a crash handler.
 *
 * @param monitorContext The event's context. NULL does nothing.
 * @param monitorId The id of the monitor raising the event. It must stay valid for as long as
 *                  the event is being handled.
 */
void kscm_fillMonitorContext(KSCrash_MonitorContext *monitorContext, const char *monitorId);

#ifdef __cplusplus
}
#endif

#endif /* KSCrashMonitorHelper_h */
