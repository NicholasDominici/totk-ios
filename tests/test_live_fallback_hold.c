/* Native <-> prepared-fallback oscillation regression, without guest bytes.
   Includes the production live-display translation unit so the real
   runtime_live_display_finish_interval() decides every interval. A pane that is
   rejected only on some intervals must not alternate the displayed shape, and a
   rejected interval must still never be presented. */
#include "../games/totk/runtime/totk_live_display.c"
#include <assert.h>

_Noreturn void runtime_fail(const char *message){fprintf(stderr,"runtime_fail: %s\n",message);abort();}
float runtime_aspect_now(void){return 4.0f/3.0f;}
static float published_camera;
void runtime_aspect_publish_live(float aspect,float viewport){(void)viewport;published_camera=aspect;}
static unsigned geometry_epochs;
void mtl_present_geometry_changed(void){geometry_epochs++;}
void *runtime_hle_wrap_named(void *function,const char *name){(void)name;return function;}

static unsigned checks;
#define CHECK(x) do { assert(x); checks++; } while(0)
static const double scene_w=951,scene_h=669; /* measured Duo inner landscape, points */

static void reset(void) {
    pthread_mutex_lock(&geometry_lock);
    active_source=(TotkLiveSource){.aspect=4.0/3.0,.width=4,.height=3,.scale=1,.valid=1};
    requested_source=(TotkLiveSource){0};requested_fallback=0;
    fallback_hold=(TotkLiveHold)TOTK_LIVE_HOLD_INITIALIZER;
    pthread_mutex_unlock(&geometry_lock);
    atomic_store(&missed_panes,0);atomic_store(&adjusted_panes,0);atomic_store(&paired_enabled,1);
    double insets[4]={0,59,21,0};
    CHECK(runtime_live_display_request_scene(scene_w,scene_h,3,insets,3));
}
static int active_fallback(void) {
    pthread_mutex_lock(&geometry_lock);int f=active_source.fallback;pthread_mutex_unlock(&geometry_lock);return f;
}
typedef int (*MissPattern)(unsigned interval,int fallback);
typedef struct {unsigned shown,dropped,shape_changes,fallback_shown,native_shown;} Run;
/* Warm up a clean native run first, as in ordinary gameplay. */
static Run run(MissPattern miss,unsigned warm,unsigned intervals) {
    reset();Run r={0};double last=0;
    for(unsigned i=0;i<warm+intervals;i++) {
        int fallback=active_fallback();
        int rejected=i>=warm && miss(i-warm,fallback);
        if(rejected)atomic_fetch_add(&missed_panes,1);
        TotkLiveSource s=runtime_live_display_finish_interval(i+1);
        /* Contract: an adapted interval with any rejected pane is never shown. */
        if(rejected && !s.fallback)CHECK(!s.valid && !s.paired);
        if(s.valid && s.fallback)CHECK(fabs(s.aspect-4.0/3.0)<1e-12);
        if(s.valid && !s.fallback && s.requested_generation)CHECK(fabs(s.aspect-scene_w/scene_h)<1e-12 && s.paired);
        if(i<warm)continue;
        if(!s.valid){r.dropped++;continue;}
        r.shown++;if(s.fallback)r.fallback_shown++;else r.native_shown++;
        if(last && s.aspect!=last)r.shape_changes++;
        last=s.aspect;
    }
    return r;
}
static int every_third(unsigned i,int fallback){(void)fallback;return i%3==2;}
static int alternate(unsigned i,int fallback){(void)fallback;return i&1;}
static int blink(unsigned i,int fallback){(void)fallback;return (i/8)&1;}
static int native_only(unsigned i,int fallback){(void)i;return !fallback;}
static int isolated(unsigned i,int fallback){(void)fallback;return i%400==399;}
static int pair_burst(unsigned i,int fallback){(void)fallback;return i%400==398 || i%400==399;}
static int persistent(unsigned i,int fallback){(void)fallback;return i>=10 && i<1000;}
static int never(unsigned i,int fallback){(void)i;(void)fallback;return 0;}

int main(void) {
    /* The bug: before the hold, an intermittent pane flipped the displayed
       shape on almost every shown frame. Now it settles into the fallback. */
    Run r=run(every_third,200,3000);
    CHECK(r.shape_changes<=1 && r.fallback_shown>=2900);
    r=run(alternate,200,3000);CHECK(r.shape_changes<=1 && r.dropped<=TOTK_LIVE_GRACE_INTERVALS+1);
    r=run(blink,200,3000);CHECK(r.shape_changes<=1 && r.dropped<=TOTK_LIVE_GRACE_INTERVALS+1);
    /* A pane rejected only in the adapted geometry retries native with doubling
       holds: bounded visible changes, and almost every frame is shown. */
    r=run(native_only,200,6000);
    CHECK(r.shape_changes<=2*(TOTK_LIVE_HOLD_MAX_LEVEL+3) && r.shown>=6000-(TOTK_LIVE_HOLD_MAX_LEVEL+8));
    /* Isolated one- or two-interval rejections inside a long native run drop
       those intervals (last frame stays) instead of flashing to 4:3 and back. */
    r=run(isolated,200,4000);CHECK(r.shape_changes==0 && r.dropped==10 && r.fallback_shown==0);
    r=run(pair_burst,200,4000);CHECK(r.shape_changes==0 && r.dropped==20 && r.fallback_shown==0);
    /* Persistent rejection: fallback within the bounded grace and held; native
       resumes only after the clean hold. */
    r=run(persistent,200,2000);
    CHECK(r.shape_changes==2 && r.dropped<=TOTK_LIVE_GRACE_INTERVALS+1);
    CHECK(r.fallback_shown>=990+TOTK_LIVE_HOLD_BASE-TOTK_LIVE_GRACE_INTERVALS-1);
    r=run(never,1,500);CHECK(r.shape_changes==0 && r.native_shown==500 && r.dropped==0);
    /* First rejection after launch (no established native run) switches at once. */
    reset();atomic_fetch_add(&missed_panes,1);(void)runtime_live_display_finish_interval(1);
    CHECK(active_fallback());CHECK(runtime_live_display_finish_interval(2).fallback);
    /* Exact hold length after the rejection clears. */
    reset();(void)runtime_live_display_finish_interval(1);
    atomic_fetch_add(&missed_panes,1);(void)runtime_live_display_finish_interval(2);CHECK(active_fallback());
    for(unsigned i=0;i<TOTK_LIVE_HOLD_BASE-1;i++){(void)runtime_live_display_finish_interval(3+i);CHECK(active_fallback());}
    (void)runtime_live_display_finish_interval(3+TOTK_LIVE_HOLD_BASE);CHECK(!active_fallback());
    CHECK(fabsf(published_camera-(float)(scene_w/scene_h))<1e-6f);
    /* An unsupported scene request still forces the fallback immediately and
       the hold never forces native over it. */
    reset();for(unsigned i=0;i<400;i++)(void)runtime_live_display_finish_interval(i+1);
    double insets[4]={0};CHECK(runtime_live_display_request_scene_mode(669,951,3,insets,1,1));
    (void)runtime_live_display_finish_interval(500);CHECK(active_fallback());
    CHECK(runtime_live_display_finish_interval(501).fallback);
    /* Pure policy: backoff caps, and a long clean native run forgets it. */
    TotkLiveHold h=TOTK_LIVE_HOLD_INITIALIZER;
    for(unsigned k=0;k<20;k++){
        CHECK(totk_live_hold_step(&h,1,1));
        while(totk_live_hold_step(&h,0,0)){}
    }
    CHECK(h.level==TOTK_LIVE_HOLD_MAX_LEVEL && totk_live_hold_length(h.level)==TOTK_LIVE_HOLD_BASE<<TOTK_LIVE_HOLD_MAX_LEVEL);
    for(unsigned i=0;i<TOTK_LIVE_HOLD_DECAY;i++)CHECK(!totk_live_hold_step(&h,0,1));
    CHECK(h.level==0);
    r=run(native_only,200,6000);printf("native-only: shown=%u dropped=%u changes=%u\n",r.shown,r.dropped,r.shape_changes);
    printf("%u live fallback hold checks passed\n",checks);
    return 0;
}
