/* Native <-> prepared-fallback hysteresis for the live narrow display.
   A completed source with any unqualified HUD geometry is still rejected (it is
   never presented and never receives a speculative transform). This policy only
   decides what the NEXT interval requests, so that a pane which comes and goes
   cannot make the picture alternate between the adapted shape and 4:3 on every
   frame. Pure, single-owner state: the guest present thread calls it under the
   geometry lock. Counts are completed guest intervals (about 30 per second). */
#pragma once
#include <stdint.h>

enum {
    /* A rejection inside a stable native run may be absorbed by dropping up to
       this many consecutive rejected intervals (the last valid frame stays on
       screen) before the fallback is requested. */
    TOTK_LIVE_GRACE_INTERVALS=2,
    /* At most one grace per this many intervals; otherwise switch at once. */
    TOTK_LIVE_GRACE_SPACING=300,
    /* Fallback is held until this many consecutive clean intervals, doubled for
       each quick re-rejection after returning native, up to the cap. */
    TOTK_LIVE_HOLD_BASE=30,
    TOTK_LIVE_HOLD_MAX_LEVEL=5,
    /* A rejection sooner than this after returning native raises the level. */
    TOTK_LIVE_HOLD_REENTRY=150,
    /* A clean native run this long forgets earlier re-rejections. */
    TOTK_LIVE_HOLD_DECAY=900
};

typedef struct {
    int holding;          /* next interval must use the prepared fallback */
    unsigned grace;       /* consecutive rejected intervals absorbed so far */
    unsigned remaining;   /* clean intervals still required to leave the fallback */
    unsigned level;       /* backoff exponent */
    uint64_t clean;       /* consecutive clean native intervals */
    uint64_t since_grace; /* intervals since the last grace started */
    uint64_t transitions; /* fallback enter/exit decisions, for diagnostics */
} TotkLiveHold;

#define TOTK_LIVE_HOLD_INITIALIZER {0,0,0,0,0,TOTK_LIVE_GRACE_SPACING,0}

static inline unsigned totk_live_hold_length(unsigned level) {
    return (unsigned)TOTK_LIVE_HOLD_BASE<<(level>TOTK_LIVE_HOLD_MAX_LEVEL?TOTK_LIVE_HOLD_MAX_LEVEL:level);
}

/* missed: the completed interval had at least one rejected HUD pane.
   was_native: that interval was rendered with the adapted (non-fallback) pair.
   Returns 1 when the next interval must request the prepared fallback. */
static inline int totk_live_hold_step(TotkLiveHold *h,int missed,int was_native) {
    if(h->since_grace<UINT64_MAX)h->since_grace++;
    if(!missed) {
        h->grace=0;
        if(h->holding) {
            if(h->remaining)h->remaining--;
            if(!h->remaining){h->holding=0;h->clean=0;h->transitions++;}
        } else {
            if(h->clean<UINT64_MAX)h->clean++;
            if(h->clean>=TOTK_LIVE_HOLD_DECAY)h->level=0;
        }
        return h->holding;
    }
    if(h->holding) {                       /* still rejected while held: restart the hold */
        h->remaining=totk_live_hold_length(h->level);
        return 1;
    }
    /* Transient rejection inside an established native run: drop the rejected
       interval(s) and keep the adapted request, bounded and rate-limited. */
    if(was_native && (h->grace || (h->clean>=TOTK_LIVE_HOLD_REENTRY && h->since_grace>=TOTK_LIVE_GRACE_SPACING)) &&
       h->grace<TOTK_LIVE_GRACE_INTERVALS) {
        if(!h->grace++)h->since_grace=0;
        return 0;
    }
    if(h->clean<TOTK_LIVE_HOLD_REENTRY && h->transitions) {
        if(h->level<TOTK_LIVE_HOLD_MAX_LEVEL)h->level++;
    }
    h->grace=0;h->holding=1;h->clean=0;h->transitions++;
    h->remaining=totk_live_hold_length(h->level);
    return 1;
}
