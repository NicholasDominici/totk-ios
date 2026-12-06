/* Horizon services reached by the current TOTK startup. Unknown operations fail. */
#include "runtime.h"
#include "savestate.h"
#include <TargetConditionals.h>
#include "ipc.h"
#include <mach/mach.h>
#include "mach_vm_compat.h"
#include <stdio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <ctype.h>
#include <string.h>
#include <sys/mman.h>

#include <time.h>
#include <unistd.h>
#include <mach/mach_time.h>
/* Guest address layout. The SDK encodes IPC buffer addresses with 39 bits (HIPC descriptor bits 36..38),
   so all guest memory must lie below 2^39. Darwin arm64 keeps 0x10_0000_0000..0x70_0000_0000 reserved,
   leaving exactly 64 GiB at 0x70_0000_0000 for the alias region (the real 39-bit Horizon size, which the
   game's allocators depend on); the stack and heap regions are reserved separately below it. */
#define GUEST_ADDRESS_LIMIT (1ULL<<39)
#define ALIAS_SPACE_AT 0x7000000000ULL
#define ALIAS_SIZE_MAX (64ULL<<30)
/* TOTK_ALIAS_GIB: alias region size reported to the game (default 64, the real 39-bit Horizon size). An iOS app signed
   without extended virtual addressing (unavailable to personal teams) gets a much smaller map: the old 6 + 16 GiB
   reservation failed on an iPhone, while 4.75 + 16 GiB fit on an iPad (A16, iPadOS 26.7). So the largest size from 16
   down to 4 GiB that fits is chosen at startup; the game maps about 3.3 GiB of it. */
#if TARGET_OS_IPHONE
#define ALIAS_DEFAULT_GIB 16
#define ALIAS_MIN_GIB 4ULL
#else
#define ALIAS_DEFAULT_GIB 64
#endif
static uint64_t alias_len;
static uint64_t alias_requested(void){const char *e=getenv("TOTK_ALIAS_GIB");uint64_t g=e?strtoull(e,NULL,0):ALIAS_DEFAULT_GIB;if(g<1||g>64)runtime_fail("TOTK_ALIAS_GIB must be 1..64");return g<<30;}
static uint64_t alias_size(void){if(!alias_len)alias_len=alias_requested();return alias_len;}
#define ALIAS_SIZE alias_size()
#define LOW_SEARCH_FROM 0x300000000ULL
#define STACK_OFF 0x10000000ULL
#define STACK_SIZE 0x10000000ULL
#define HEAP_OFF (STACK_OFF+STACK_SIZE+0x10000000ULL)
#define HEAP_CAP (4ULL<<30)   /* 1.4.3 sets a 2.2 GiB heap during nninitStartup */
#if TARGET_OS_IPHONE
#define LOW_SIZE (HEAP_OFF+HEAP_CAP)   /* iOS: no slack after the heap cap; address space is scarce */
#else
#define LOW_SIZE (6ULL<<30)
#endif
static uint8_t *alias_space,*low_space,*heap;
static size_t heap_size;
static unsigned char alias_pages[ALIAS_SIZE_MAX/4096];
/* 4 KiB guest pages that are unmapped but whose host 16 KiB page is still committed with old contents: only these are
   zeroed when mapped again. Every other free page is untouched anonymous memory (zero on first touch), so mapping does
   not make it resident; a fully free 16 KiB host page is handed back to the system (fresh anonymous mapping). On the
   iPhone, where the app may use about 4 GB in total, memory the game maps but never touches must stay unbacked. */
static unsigned char alias_stale[ALIAS_SIZE_MAX/4096];
static uint64_t alias_bytes;

/* Fixed-address 8 MiB main-thread stack (0x7240000000) with a 16 KiB PROT_NONE guard page below it.
   Keeping main thread off the host pthread stack guarantees its stack frames are captured/restored
   bit-for-bit on same-session Load State AND sit at the exact same virtual address across cold boots. */
#define MAIN_STACK_SZ (8u << 20)
#define MAIN_STACK_GUARD 16384u
static uint8_t *g_main_stack;

void *dm_svc_main_stack_top(void) {
 if (!g_main_stack) {
  static const uintptr_t hints[] = { 0x7240000000ULL, 0x7340000000ULL, 0x160000000ULL };
  size_t total = MAIN_STACK_GUARD + MAIN_STACK_SZ;
  uint8_t *got = MAP_FAILED;
  for (size_t i = 0; i < sizeof(hints) / sizeof(hints[0]); i++) {
   vm_address_t req = (vm_address_t)(hints[i] - MAIN_STACK_GUARD);
   if (vm_allocate(mach_task_self(), &req, total, VM_FLAGS_FIXED) == KERN_SUCCESS) {
    got = (uint8_t *)req;
    break;
   }
  }
  if (got == MAP_FAILED) got = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
  if (got == MAP_FAILED) runtime_fail("reserve guest main stack");
  mprotect(got, MAIN_STACK_GUARD, PROT_NONE);
  g_main_stack = got + MAIN_STACK_GUARD;
  fprintf(stderr, "[totk] guest main stack %p +%#x\n", g_main_stack, MAIN_STACK_SZ);
 }
 return g_main_stack + MAIN_STACK_SZ - 64;
}
uintptr_t dm_svc_main_stack_base(void) { return (uintptr_t)g_main_stack; }
uintptr_t dm_svc_as_base(void) { return (uintptr_t)low_space; }
size_t dm_svc_as_size(void) { return low_space ? (size_t)LOW_SIZE : 0; }
uintptr_t dm_svc_alias_base(void) { return (uintptr_t)alias_space; }
size_t dm_svc_alias_size(void) { return alias_space ? (size_t)alias_len : 0; }

int dm_guest_as_contains(uintptr_t a) {
 if (low_space && a >= (uintptr_t)low_space && a - (uintptr_t)low_space < LOW_SIZE) return 1;
 if (alias_space && alias_len && a >= (uintptr_t)alias_space && a - (uintptr_t)alias_space < alias_len) return 1;
 if (g_main_stack && a >= (uintptr_t)g_main_stack && a - (uintptr_t)g_main_stack < MAIN_STACK_SZ) return 1;
 return 0;
}
#define SYSTEM_RESOURCE_BUDGET (32ULL<<20)
#define APP_POOL app_pool()
static uint64_t app_pool(void){static uint64_t v;if(!v){const char *e=getenv("TOTK_APP_POOL");uint64_t extra=(runtime_output_res_extra_bytes()+0x1fffff)&~0x1fffffULL;
 v=e?strtoull(e,NULL,0):0xcd500000ULL+extra;if(!e&&extra)fprintf(stderr,"[totk] application pool %#llx: +%llu MiB for the true-2K texture heaps (TOTK_OUTPUT_RES)\n",(unsigned long long)v,(unsigned long long)(extra>>20));}return v;}
/* TOTK: application memory pool reported to the game (default: retail 3.2 GiB; TOTK_OUTPUT_RES adds what its HeapDef overlay gives the texture heaps) */
#define ALIAS_START ((uintptr_t)alias_space)
#define STACK_START ((uintptr_t)low_space+STACK_OFF)
#define ASLR_START ((uintptr_t)low_space)
#if TARGET_OS_IPHONE
#define ASLR_SIZE (ALIAS_START+ALIAS_SIZE-(uintptr_t)low_space)   /* iOS: everything the process can map ends far below 2^39 */
#else
#define ASLR_SIZE (GUEST_ADDRESS_LIMIT-(uintptr_t)low_space)
#endif
static uint8_t *reserve_fixed(uint64_t at,uint64_t size){
 mach_vm_address_t a=at;   /* FIXED without OVERWRITE: fails instead of replacing an existing mapping */
 return mach_vm_map(mach_task_self(),&a,size,0,VM_FLAGS_FIXED,MEMORY_OBJECT_NULL,0,FALSE,VM_PROT_NONE,VM_PROT_ALL,VM_INHERIT_DEFAULT)==KERN_SUCCESS?(uint8_t *)(uintptr_t)a:NULL;
}
#if TARGET_OS_IPHONE
#define GUEST_ALIGN (2ULL<<20)
/* Reserve size bytes in the lowest free gap of this process's map above 4 GiB (2 MiB aligned). The end of the map is
   not reported, so the last gap is only tried; FIXED fails there with KERN_NO_SPACE when it reaches past the end. */
static uint8_t *reserve_in_gap(uint64_t size,int log){
 uint64_t prev=1ULL<<32;
 for(;;){
  mach_vm_address_t r=prev;mach_vm_size_t rsize=0;vm_region_basic_info_data_64_t info;mach_msg_type_number_t n=VM_REGION_BASIC_INFO_COUNT_64;mach_port_t obj=MACH_PORT_NULL;
  int more=mach_vm_region(mach_task_self(),&r,&rsize,VM_REGION_BASIC_INFO_64,(vm_region_info_t)&info,&n,&obj)==KERN_SUCCESS;
  uint64_t start=(prev+GUEST_ALIGN-1)&~(GUEST_ALIGN-1),end=more?r:GUEST_ADDRESS_LIMIT;
  if(end>start&&end-start>=(256ULL<<20)&&log)fprintf(stderr,"[totk-mem] free %#llx..%s%#llx\n",(unsigned long long)start,more?"":"(end of map, at most) ",(unsigned long long)end);
  if(end>start&&end-start>=size){uint8_t *p=reserve_fixed(start,size);if(p)return p;}
  if(!more)return NULL;
  prev=r+rsize;
 }
}
#endif
static void memory_init(void) {
 if(alias_space)return;
#if TARGET_OS_IPHONE
 /* Try deterministic fixed virtual addresses first (0x7000000000 for stack+heap, 0x7400000000 for alias)
    so guest heap/stack/alias addresses stay identical across launches for cross-session save state resume.
    Leaves 0x7200000000..0x73FFFFFFFF open for fixed guest modules, main stack, TLS arena, NVN cmd arena, and vpools. */
 {
  uint64_t want=alias_requested(),least=getenv("TOTK_ALIAS_GIB")?want:(ALIAS_MIN_GIB<<30);
  uint8_t *fl=reserve_fixed(0x7000000000ULL,LOW_SIZE);
  if(fl){
   for(uint64_t a=want;a>=least&&!alias_space;a-=1ULL<<30){
    if(0x7400000000ULL+a<=GUEST_ADDRESS_LIMIT && (alias_space=reserve_fixed(0x7400000000ULL,a))){
     low_space=fl; alias_len=a;
    }
   }
   if(!low_space)mach_vm_deallocate(mach_task_self(),(mach_vm_address_t)(uintptr_t)fl,LOW_SIZE);
  }
 }
 if(!low_space){
  /* Fallback for devices without extended virtual addressing: side-by-side in lowest free gap. */
  uint64_t want=alias_requested(),least=getenv("TOTK_ALIAS_GIB")?want:(ALIAS_MIN_GIB<<30);
  for(uint64_t a=want;a>=least&&!low_space;a-=1ULL<<30)if((low_space=reserve_in_gap(LOW_SIZE+a,0)))alias_len=a;
  if(!low_space){reserve_in_gap(UINT64_MAX,1);runtime_fail("reserve guest stack, heap and alias regions");}
  alias_space=low_space+LOW_SIZE;
 }
#else
 /* macOS: try deterministic fixed layout first (low_space at 0x7000000000, alias_space at 0x7400000000 up to 48 GiB)
    matching iOS so cold-boot save states see bit-identical virtual addresses. */
 if(!getenv("TOTK_ALIAS_GIB") || alias_requested()<=(48ULL<<30)){
  uint64_t want=alias_requested();
  if(want>(48ULL<<30))want=48ULL<<30;
  uint64_t least=getenv("TOTK_ALIAS_GIB")?want:(8ULL<<30);
  uint8_t *fl=reserve_fixed(0x7000000000ULL,LOW_SIZE);
  if(fl){
   for(uint64_t a=want;a>=least&&!alias_space;a-=4ULL<<30){
    if(0x7400000000ULL+a<=GUEST_ADDRESS_LIMIT && (alias_space=reserve_fixed(0x7400000000ULL,a))){
     low_space=fl; alias_len=a;
    }
    if(a<least+(4ULL<<30))break;
   }
   if(!low_space)mach_vm_deallocate(mach_task_self(),(mach_vm_address_t)(uintptr_t)fl,LOW_SIZE);
  }
 }
 if(!low_space){
  alias_space=reserve_fixed(ALIAS_SPACE_AT,ALIAS_SIZE);
  if(alias_space)for(uint64_t at=LOW_SEARCH_FROM;at+LOW_SIZE<=ALIAS_SPACE_AT&&!low_space;at+=1ULL<<30)low_space=reserve_fixed(at,LOW_SIZE);
  if(!low_space){
   if(alias_space)mach_vm_deallocate(mach_task_self(),(mach_vm_address_t)(uintptr_t)alias_space,ALIAS_SIZE);
   uint64_t want=alias_requested(),least=getenv("TOTK_ALIAS_GIB")?want:(8ULL<<30);
   for(uint64_t g=want;!low_space;g-=4ULL<<30){
    for(uint64_t at=LOW_SEARCH_FROM;at+LOW_SIZE+g<=GUEST_ADDRESS_LIMIT&&!low_space;at+=1ULL<<30)
     if((low_space=reserve_fixed(at,LOW_SIZE+g)))alias_len=g;
    if(g<least+(4ULL<<30))break;
   }
   if(!low_space)runtime_fail(getenv("TOTK_ALIAS_GIB")?"reserve guest stack, heap and the TOTK_ALIAS_GIB alias region below 2^39":"reserve guest stack, heap and alias regions below 2^39");
   alias_space=low_space+LOW_SIZE;
  }
 }
#endif
 heap=low_space+HEAP_OFF;
 fprintf(stderr,"[totk] guest layout: alias %#llx+%#llx stack %#llx+%#llx heap %#llx (cap %#llx)\n",(unsigned long long)ALIAS_START,ALIAS_SIZE,(unsigned long long)STACK_START,STACK_SIZE,(unsigned long long)(uintptr_t)heap,HEAP_CAP);
}
/* Scoped stack moves: independent host backing, copy back on unmap.
 * Logical accounting is 4 KiB; Darwin protections are rounded to 16 KiB.
 * The leading/trailing partial source pages cannot be isolated on this host.
 */
static pthread_mutex_t memory_lock=PTHREAD_MUTEX_INITIALIZER;
typedef struct{uint64_t dst,src,size;} StackMap;static StackMap stack_maps[4096];static unsigned nstack_maps;
static int overlaps(uint64_t a,uint64_t n,uint64_t b,uint64_t m){return a<b+m&&b<a+n;}
static uint64_t stack_move(int unmap,uint64_t dst,uint64_t src,uint64_t size){
 if(!size||((dst|src|size)&4095))return 0xcc01;
 if(dst<STACK_START||size>STACK_SIZE||dst-STACK_START>STACK_SIZE-size)return 0xdc01;
 int inHeap=src>=(uintptr_t)heap&&size<=heap_size&&src-(uintptr_t)heap<=heap_size-size;
 uint64_t aliasStart=ALIAS_START;
 int inAlias=src>=aliasStart&&size<=ALIAS_SIZE&&src-aliasStart<=ALIAS_SIZE-size;
 if(!inHeap&&!inAlias)return 0xdc01;
 pthread_mutex_lock(&memory_lock);
 if(inAlias){unsigned first=(unsigned)((src-aliasStart)/4096);for(uint64_t i=0;i<size/4096;i++)if(!alias_pages[first+i]){pthread_mutex_unlock(&memory_lock);return 0xdc01;}}

 unsigned found=nstack_maps;for(unsigned i=0;i<nstack_maps;i++)if(stack_maps[i].dst==dst&&stack_maps[i].src==src&&stack_maps[i].size==size)found=i;
 uint64_t lo=dst&~0x3fffULL,hi=(dst+size+0x3fff)&~0x3fffULL;
 uint64_t slo=(src+0x3fff)&~0x3fffULL,shi=(src+size)&~0x3fffULL;
 if(unmap){
  if(found==nstack_maps){pthread_mutex_unlock(&memory_lock);return 0xd401;}
  if(shi>slo&&mprotect((void *)slo,shi-slo,PROT_READ|PROT_WRITE))runtime_fail("restore moved stack source");
  memcpy((void *)src,(const void *)dst,size);stack_maps[found]=stack_maps[--nstack_maps];
  for(uint64_t page=lo;page<hi;page+=0x4000){int used=0;for(unsigned i=0;i<nstack_maps;i++)if(overlaps(page,0x4000,stack_maps[i].dst,stack_maps[i].size))used=1;
   if(!used&&mprotect((void *)page,0x4000,PROT_NONE))runtime_fail("decommit moved stack");}
 }else{
  if(nstack_maps==4096){pthread_mutex_unlock(&memory_lock);return 0xd401;}
  for(unsigned i=0;i<nstack_maps;i++)if(overlaps(dst,size,stack_maps[i].dst,stack_maps[i].size)||overlaps(src,size,stack_maps[i].src,stack_maps[i].size)){pthread_mutex_unlock(&memory_lock);return 0xdc01;}
  if(mprotect((void *)lo,hi-lo,PROT_READ|PROT_WRITE))runtime_fail("commit moved stack");memcpy((void *)dst,(const void *)src,size);
  if(shi>slo&&mprotect((void *)slo,shi-slo,PROT_NONE))runtime_fail("protect moved stack source");
  stack_maps[nstack_maps++]=(StackMap){dst,src,size};
 }
 pthread_mutex_unlock(&memory_lock);return 0;
}
static uint64_t alias_map(int unmap,uint64_t addr,uint64_t size){
 uint64_t start=ALIAS_START;
 if(!size||((addr|size)&4095))return 0xcc01;
 if(addr<start||size>ALIAS_SIZE||addr-start>ALIAS_SIZE-size)return 0xdc01;
 pthread_mutex_lock(&memory_lock);unsigned first=(unsigned)((addr-start)/4096),count=(unsigned)(size/4096);
 /* Horizon MapPhysicalMemory maps only the pages of the range that are still unmapped and leaves mapped pages (and their
    contents) untouched; TOTK's physical-memory heaps grow by re-mapping ranges that overlap what they already own. */
 uint64_t fresh=0;if(!unmap)for(unsigned i=0;i<count;i++)if(!alias_pages[first+i])fresh+=4096;
 /* Physical-memory resource reservation failure is LimitReached (132), not
    InvalidCurrentMemory (106). The original SDK maps LimitReached to its
    recoverable out-of-memory result; 0xd401 makes AllocateMemoryPages abort. */
 if(!unmap&&fresh+alias_bytes+heap_size+runtime_image_bytes()>APP_POOL){
  pthread_mutex_unlock(&memory_lock);
  const char *negative=getenv("TOTK_PROBE_NEGATIVE");
  return negative&&atoi(negative)==14?0xd401:0x10801;
 }
 if(unmap){
  for(unsigned i=0;i<nstack_maps;i++)if(overlaps(addr,size,stack_maps[i].src,stack_maps[i].size)){pthread_mutex_unlock(&memory_lock);return 0xdc01;}
  uint64_t released=0;for(unsigned i=0;i<count;i++)if(alias_pages[first+i]){alias_pages[first+i]=0;alias_stale[first+i]=1;released+=4096;}alias_bytes-=released;
  uint64_t low=addr&~0x3fffULL,high=(addr+size+0x3fff)&~0x3fffULL;
  for(uint64_t page=low;page<high;page+=0x4000){unsigned p=(unsigned)((page-start)/4096);if(!alias_pages[p]&&!alias_pages[p+1]&&!alias_pages[p+2]&&!alias_pages[p+3]){
   if(mmap((void *)page,0x4000,PROT_NONE,MAP_FIXED|MAP_PRIVATE|MAP_ANON,-1,0)!=(void *)page)runtime_fail("decommit physical alias page");
   memset(alias_stale+p,0,4);}}
 }else if(fresh){
  uint64_t low=addr&~0x3fffULL,high=(addr+size+0x3fff)&~0x3fffULL;
  if(mprotect((void *)low,high-low,PROT_READ|PROT_WRITE))runtime_fail("commit physical alias pages");
  for(unsigned i=0;i<count;i++)if(!alias_pages[first+i]){   /* new pages only: zero-filled like fresh pool pages */
   if(alias_stale[first+i]){memset((void *)(addr+(uint64_t)i*4096),0,4096);alias_stale[first+i]=0;}
   alias_pages[first+i]=1;}
  alias_bytes+=fresh;
 }
 pthread_mutex_unlock(&memory_lock);return 0;
}
uint64_t runtime_heap_base(void){return (uintptr_t)heap;}
/* Guest memory the game has committed (heap size + mapped alias pages), for memory reports (iOS app monitor). */
void runtime_guest_committed(uint64_t *heap_bytes,uint64_t *alias_mapped){*heap_bytes=heap_size;*alias_mapped=alias_bytes;}
/* Physical memory behind the guest regions (stack+heap and alias): resident pages, of which dirty, and pages the system
   compressed. Committed sizes overstate what the game uses; these are what count against the iOS memory limit. */
static void region_pages(uint64_t a,uint64_t end,uint64_t *resident,uint64_t *dirty,uint64_t *compressed){
 while(a<end){vm_address_t va=(vm_address_t)a;vm_size_t vs=0;natural_t depth=0;vm_region_submap_info_data_64_t info;mach_msg_type_number_t cnt=VM_REGION_SUBMAP_INFO_COUNT_64;
  if(vm_region_recurse_64(mach_task_self(),&va,&vs,&depth,(vm_region_recurse_info_t)&info,&cnt)!=KERN_SUCCESS||va>=end)break;
  *resident+=(uint64_t)info.pages_resident*vm_page_size;*dirty+=(uint64_t)info.pages_dirtied*vm_page_size;*compressed+=(uint64_t)info.pages_swapped_out*vm_page_size;
  a=(uint64_t)va+vs;}
}
void runtime_guest_resident(uint64_t *resident,uint64_t *dirty,uint64_t *compressed){
 *resident=*dirty=*compressed=0;if(!low_space)return;
 region_pages((uintptr_t)low_space,(uintptr_t)low_space+LOW_SIZE,resident,dirty,compressed);
 region_pages(ALIAS_START,ALIAS_START+ALIAS_SIZE,resident,dirty,compressed);
}
static void host_diag_init(void) { fprintf(stderr,"[totk] native diagnostics initialized\n"); }
static void host_oe_init(void) { fprintf(stderr,"[totk] application environment: local macOS process\n"); }
static void host_aoc_init(void) { fprintf(stderr,"[totk] add-on content: no DLC\n"); }
static int host_aoc_count(void) { return 0; }
static int host_aoc_list(int *out,int offset,int count) {
 (void)out;if(offset<0||count<0)runtime_fail("invalid add-on content list range");return 0;
}
static void host_error_init(void) { fprintf(stderr,"[totk] error contexts: local diagnostics\n"); }
static void host_fs_init(void) { runtime_fs_init(); }
static void host_pctl_init(void) { fprintf(stderr,"[totk] local application parental controls initialized\n"); }
static void host_abort_init(void) { fprintf(stderr,"[totk] native crash observer initialized\n"); }
static void observed_os_init(uint64_t h,uint64_t args) {
 fprintf(stderr,"[totk] ENTER nnosInitialize\n");((void(*)(uint64_t,uint64_t))runtime_symbol("nnosInitialize"))(h,args);fprintf(stderr,"[totk] RETURN nnosInitialize\n");
}
static void observed_sdk_init(void) { fprintf(stderr,"[totk] ENTER nninitInitializeSdkModule\n");((void(*)(void))runtime_symbol("nninitInitializeSdkModule"))();fprintf(stderr,"[totk] RETURN nninitInitializeSdkModule\n"); }
static void observed_startup(void) { fprintf(stderr,"[totk] ENTER nninitStartup\n");((void(*)(void))runtime_symbol("nninitStartup"))();fprintf(stderr,"[totk] RETURN nninitStartup\n"); }
static void observed_main(void) { fprintf(stderr,"[totk] ENTER nnMain\n");((void(*)(void))runtime_symbol("nnMain"))();fprintf(stderr,"[totk] RETURN nnMain\n"); }
static void cpu_boost(int mode) { if(mode<0||mode>2)runtime_fail("unknown CPU boost mode");fprintf(stderr,"[totk] CPU boost request %d: macOS manages CPU frequency\n",mode); }
/* TOTK_OPERATION_MODE=handheld reports the Switch handheld mode (oe OperationMode 0, PerformanceMode Normal 0) instead of
   docked (1, Boost 1): the game then uses its own handheld settings (1280x720 output, lower internal resolution), which
   Nintendo made for half the docked GPU clock. Read once; any other value stops the start. */
static int handheld_mode(void) {static int v=-1;if(v<0){const char *e=getenv("TOTK_OPERATION_MODE");int h;if(!e||!strcmp(e,"docked"))h=0;else if(!strcmp(e,"handheld"))h=1;else runtime_fail("TOTK_OPERATION_MODE must be docked or handheld");
 fprintf(stderr,"[totk] operation mode reported to the game: %s\n",h?"handheld (performance normal)":"docked (performance boost)");v=h;}return v;}
int runtime_handheld_mode(void){return handheld_mode();}   /* runtime/input.c: the pad is the handheld controller then */
static int operation_mode(void) {return handheld_mode()?0:1;}
static int performance_mode(void) {return handheld_mode()?0:1;}
static int focus_policy;
static void focus_mode(int mode) {if(mode<0||mode>3)runtime_fail("unknown focus handling mode");focus_policy=mode;runtime_startup_checkpoint((uintptr_t)__builtin_return_address(0));fprintf(stderr,"[totk] focus policy stored: %d (window lifecycle pending)\n",focus_policy);}
static int focus_state(void) {return runtime_front_focus();}
static unsigned resume_notification,operation_notification,performance_notification;
static void resume_enabled(unsigned value) {resume_notification=value&255;}
static void operation_enabled(unsigned value) {operation_notification=value&255;}
static void performance_enabled(unsigned value) {performance_notification=value&255;}
static uint32_t performance_configuration[2];
static void performance_config(int mode,int cfg) {if(mode<0||mode>1)runtime_fail("invalid performance mode");performance_configuration[mode]=(uint32_t)cfg;fprintf(stderr,"[totk] performance request mode=%d cfg=%x: native macOS scheduling\n",mode,(uint32_t)cfg);}
/* The game's language: TOTK_LANG as given (a Switch language code), otherwise from a locale: TOTK_LOCALE, which the
   launcher sets to the app's first preferred language (BCP 47, e.g. "pt-BR"; it follows a per-app language), or else
   the Mac's current locale. Brazil maps to "pt-BR" only in the 1.4.3 build, whose RomFS has the official USpt text. */
static uint64_t desired_language(void) {
 const char *explicit=getenv("TOTK_LANG");char code[8]={0};
 if(explicit){if(strlen(explicit)>7)runtime_fail("language code too long");memcpy(code,explicit,strlen(explicit));}
 else {
  char language[16]={0},region[4]={0};const char *tag=getenv("TOTK_LOCALE");
  if(tag&&*tag){
   size_t n=strcspn(tag,"-_");if(n<sizeof(language))memcpy(language,tag,n);
   for(const char *p=tag+n;*p;){p+=strspn(p,"-_");size_t k=strcspn(p,"-_");
    if(k==2&&isalpha((unsigned char)p[0])&&isalpha((unsigned char)p[1])){region[0]=(char)toupper((unsigned char)p[0]);region[1]=(char)toupper((unsigned char)p[1]);}
    p+=k;}
  } else {
   CFLocaleRef locale=CFLocaleCopyCurrent();
   CFStringRef value=CFLocaleGetValue(locale,kCFLocaleLanguageCode);
   if(value)CFStringGetCString(value,language,sizeof(language),kCFStringEncodingUTF8);
   value=CFLocaleGetValue(locale,kCFLocaleCountryCode);
   if(value)CFStringGetCString(value,region,sizeof(region),kCFStringEncodingUTF8);CFRelease(locale);
  }
#ifdef TOTK_GAME_V143
  const char *portuguese=!strcmp(region,"BR")?"pt-BR":"pt";
#else
  const char *portuguese="pt";
#endif
  const char *selected=!strcmp(language,"ja")?"ja":!strcmp(language,"de")?"de":!strcmp(language,"fr")?"fr":!strcmp(language,"es")?"es":!strcmp(language,"it")?"it":!strcmp(language,"nl")?"nl":!strcmp(language,"ru")?"ru":!strcmp(language,"ko")?"ko":!strcmp(language,"zh")?"zh-Hans":!strcmp(language,"pt")?portuguese:"en-US";
  memcpy(code,selected,strlen(selected));
 }
 uint64_t result;memcpy(&result,code,8);return result;
}
static uint32_t observed_region(uint64_t *out,uint64_t size){
 uint8_t *fn=runtime_symbol("_ZN2nn2os21AllocateAddressRegionEPmm");uint32_t r=((uint32_t(*)(uint64_t *,uint64_t))fn)(out,size);
 fprintf(stderr,"[totk] AllocateAddressRegion size=%llx result=%x address=%llx\n",(unsigned long long)size,r,(unsigned long long)(r?0:*out));
 if(r&&getenv("TOTK_TRACE_VAMM")){
  uint8_t *sdk=fn-0x12ca60;uint64_t root;memcpy(&root,sdk+0xd16bb8,8);uint64_t *v=(void *)(uintptr_t)(root+0x418);
  for(unsigned i=0;i<10;i++)fprintf(stderr,"[totk] VAMM +%x=%llx\n",i*8,(unsigned long long)v[i]);
  if(v[8]){uint64_t *a=(void *)(uintptr_t)v[8];for(unsigned i=0;i<12;i++)fprintf(stderr,"[totk] allocator +%x=%llx\n",i*8,(unsigned long long)a[i]);if(a[2]){uint64_t *node=(void *)(uintptr_t)a[2];for(unsigned i=0;i<12;i++)fprintf(stderr,"[totk] node +%x=%llx\n",i*8,(unsigned long long)node[i]);}}
 }
 return r;
}
static uint32_t observed_pages(uint64_t addr,uint64_t size){uint32_t r=((uint32_t(*)(uint64_t,uint64_t))runtime_symbol("_ZN2nn2os19AllocateMemoryPagesEmm"))(addr,size);fprintf(stderr,"[totk] AllocateMemoryPages address=%llx size=%llx result=%x\n",(unsigned long long)addr,(unsigned long long)size,r);return r;}
void *runtime_observer(const char *name) {
 static const struct {const char *name;void *fn;} entries[]={
 {"_ZN2nn2os21AllocateAddressRegionEPmm",observed_region},{"_ZN2nn2os19AllocateMemoryPagesEmm",observed_pages},{"nnosInitialize",observed_os_init},{"nninitInitializeSdkModule",observed_sdk_init},{"nninitStartup",observed_startup},{"nnMain",observed_main}};
 for(size_t i=0;i<sizeof(entries)/sizeof(entries[0]);i++)if(!strcmp(name,entries[i].name))return entries[i].fn;return NULL;
}
void *runtime_override(const char *name) {
 static const struct {const char *name;void *fn;} entries[]={
  {"_ZN2nn2oe18GetDesiredLanguageEv",desired_language},
  {"_ZN2nn2oe27SetPerformanceConfigurationENS0_15PerformanceModeEi",performance_config},
  {"_ZN2nn2oe15SetCpuBoostModeENS0_12CpuBoostModeE",cpu_boost},{"_ZN2nn2oe16GetOperationModeEv",operation_mode},{"_ZN2nn2oe18GetPerformanceModeEv",performance_mode},
  {"_ZN2nn2oe20SetFocusHandlingModeENS0_17FocusHandlingModeE",focus_mode},{"_ZN2nn2oe20GetCurrentFocusStateEv",focus_state},
  {"_ZN2nn2oe28SetResumeNotificationEnabledEb",resume_enabled},{"_ZN2nn2oe42SetOperationModeChangedNotificationEnabledEb",operation_enabled},{"_ZN2nn2oe44SetPerformanceModeChangedNotificationEnabledEb",performance_enabled},
  {"nndiagStartup",host_diag_init},{"_ZN2nn2oe10InitializeEv",host_oe_init},{"_ZN2nn3aoc10InitializeEv",host_aoc_init},
  {"_ZN2nn3aoc17CountAddOnContentEv",host_aoc_count},{"_ZN2nn3aoc16ListAddOnContentEPiii",host_aoc_list},
  {"_ZN2nn3err26InitializeContextWriterApiEv",host_error_init},{"_ZN2nn2fs24InitializeForApplicationEv",host_fs_init},
  {"_ZN2nn4pctl10InitializeEv",host_pctl_init},{"_ZN2nn4diag34InitializeApplicationAbortObserverEv",host_abort_init}};
 for(size_t i=0;i<sizeof(entries)/sizeof(entries[0]);i++)if(!strcmp(name,entries[i].name))return entries[i].fn;
 void *input=runtime_input_override(name);if(input)return input;void *font=runtime_font_override(name);if(font)return font;void *codec=runtime_codec_override(name);if(codec)return codec;void *movie=runtime_movie_override(name);if(movie)return movie;void *clock=runtime_time_override(name);if(clock)return clock;void *applet=runtime_applet_override(name);if(applet)return applet;void *swkbd=runtime_swkbd_override(name);if(swkbd)return swkbd;void *account=runtime_account_override(name);if(account)return account;void *fs=runtime_fs_override(name);if(fs)return fs;void *front=runtime_front_override(name);return front?front:runtime_gfx_override(name);
}
void runtime_core_checkpoint(void);
uint64_t runtime_svc(unsigned num,uint64_t *r,const char *module,uint64_t offset) {
 runtime_core_checkpoint();
 // Successful SVCs occur several times per frame. Keep the detailed trace available
 // for diagnostics without formatting and writing every call during normal play.
 static _Atomic int trace=-1;int enabled=atomic_load_explicit(&trace,memory_order_relaxed);
 if(enabled<0){enabled=getenv("TOTK_TRACE_SVC")!=NULL;atomic_store_explicit(&trace,enabled,memory_order_relaxed);}
 if(enabled)fprintf(stderr,"[totk] SVC 0x%x at %s+0x%llx x0=0x%llx x1=0x%llx x2=0x%llx x3=0x%llx\n",num,module,(unsigned long long)offset,(unsigned long long)r[0],(unsigned long long)r[1],(unsigned long long)r[2],(unsigned long long)r[3]);
 if(svc_thread((int)num,r))return r[0];
 if(runtime_ipc_svc(num,r))return r[0];
 memory_init();
 switch(num) {
 case 0x02:r[0]=runtime_module_permission(r[0],r[1],(unsigned)r[2]);return r[0];
 case 0x03:r[0]=runtime_module_lock_permission(r[0],r[1],(unsigned)r[2],(unsigned)r[3]);return r[0];
 case 0x29: {
  uint64_t value=0;unsigned id=(unsigned)r[1];
  switch(id) {
  case 0:value=7;break;case 1:value=0x0ffffffff0000000ULL;break;
  case 2:value=ALIAS_START;break;case 3:value=ALIAS_SIZE;break;
  case 4:value=(uintptr_t)heap;break;case 5:value=HEAP_CAP;break;
  case 6:case 21:value=APP_POOL;break;case 7:case 22:value=runtime_image_bytes()+heap_size+alias_bytes;
   { static unsigned polls; if(getenv("TOTK_MEM_LOG")&&(polls++%600)==0) fprintf(stderr,"[totk-mem] GetInfo(%u) total=%#llx used=%#llx image=%#llx heap=%#llx alias=%#llx\n",id,(unsigned long long)APP_POOL,(unsigned long long)value,(unsigned long long)runtime_image_bytes(),(unsigned long long)heap_size,(unsigned long long)alias_bytes); }
   break;
  case 8:value=0;break;case 10:value=0;break;
  case 11:arc4random_buf(&value,8);break;
  case 12:value=ASLR_START;break;case 13:value=ASLR_SIZE;break;
  case 14:value=STACK_START;break;case 15:value=STACK_SIZE;break;
  case 16:value=SYSTEM_RESOURCE_BUDGET;break;case 17:value=sizeof(stack_maps)+sizeof(alias_pages);break;case 18:value=0x0100f2c0115b6000ULL;break;
  case 20:value=(uintptr_t)dm_tls_user_exc_addr();break;   /* UserExceptionContextAddress in fixed TLS arena so address is identical across cold boots */
  case 23:value=1;break;
  /* AliasRegionExtraSize (18.0.0+): our alias reservation contains no
   * kernel-owned extension outside the range reported by ids 2 and 3. */
  case 28:value=0;break;
  default:fprintf(stderr,"unknown GetInfo id %u\n",id);runtime_fail("GetInfo id not implemented");
  }
  r[0]=0;r[1]=value;return 0;
 }
 case 0x2c:case 0x2d:{uint64_t a=r[0],n=r[1];r[0]=alias_map(num==0x2d,a,n);
  if(getenv("TOTK_MEM_LOG"))fprintf(stderr,"[totk-mem] %sMapPhysicalMemory %#llx+%#llx -> %#llx alias=%#llx remaining=%#llx\n",num==0x2d?"Un":"",(unsigned long long)a,(unsigned long long)n,(unsigned long long)r[0],(unsigned long long)alias_bytes,(unsigned long long)(APP_POOL-runtime_image_bytes()-heap_size-alias_bytes));
  if(r[0])fprintf(stderr,"[totk] %sMapPhysicalMemory %#llx+%#llx failed %#llx (alias %#llx used, heap %#llx)\n",num==0x2d?"Un":"",(unsigned long long)a,(unsigned long long)n,(unsigned long long)r[0],(unsigned long long)alias_bytes,(unsigned long long)heap_size);return r[0];}
 case 0x04:case 0x05:r[0]=stack_move(num==5,r[0],r[1],r[2]);return r[0];
 case 0x06: {
  uint64_t addr=r[2],base=addr&~0xfffULL,size=0x1000;unsigned state=0,perm=0,attr=0;
  uintptr_t top=(uintptr_t)pthread_get_stackaddr_np(pthread_self());size_t stack=pthread_get_stacksize_np(pthread_self());
  if(g_main_stack && addr>=(uintptr_t)g_main_stack && addr<(uintptr_t)g_main_stack+MAIN_STACK_SZ){base=(uintptr_t)g_main_stack;size=MAIN_STACK_SZ;state=0xb;perm=3;}
  else if(addr>=top-stack&&addr<top){base=top-stack;size=stack;state=0xb;perm=3;}
  else if(addr>=(uintptr_t)heap&&addr<(uintptr_t)heap+heap_size){base=(uintptr_t)heap;size=heap_size;state=5;perm=3;}
  else if(addr>=(uintptr_t)low_space&&addr<(uintptr_t)low_space+LOW_SIZE){base=(uintptr_t)low_space;size=LOW_SIZE;if(addr<(uintptr_t)heap){size=(uintptr_t)heap-base;}else{base=(uintptr_t)heap+heap_size;size=(uintptr_t)low_space+LOW_SIZE-base;}}
  else if(runtime_module_query(addr,&base,&size,&state,&perm,&attr)){}
  else if(addr>=(uintptr_t)low_space+LOW_SIZE&&addr<ALIAS_START){base=(uintptr_t)low_space+LOW_SIZE;size=ALIAS_START-base;state=0x10;perm=0;}   /* host-owned: Inaccessible */
  else if(!addr){base=0;size=ASLR_START;state=0;perm=0;}
  else {state=3;perm=5;}
  pthread_mutex_lock(&memory_lock);
  if(addr>=ALIAS_START&&addr<ALIAS_START+ALIAS_SIZE){
   unsigned p=(unsigned)((addr-ALIAS_START)/4096),low=p,high=p+1;unsigned allocated=alias_pages[p];
   while(low>0&&alias_pages[low-1]==allocated)low--;while(high<sizeof(alias_pages)&&alias_pages[high]==allocated)high++;
   base=ALIAS_START+(uint64_t)low*4096;size=(uint64_t)(high-low)*4096;state=allocated?5:0;perm=allocated?3:0;
  }
  for(unsigned i=0;i<nstack_maps;i++){
   StackMap *m=&stack_maps[i];uint64_t end=m->dst+m->size,send=m->src+m->size;
   if(addr>=m->dst&&addr<end){base=m->dst;size=m->size;state=0xb;perm=3;break;}
   if(addr>=m->src&&addr<send){base=m->src;size=m->size;state=5;perm=0;attr=4;break;}
   if(state==0){uint64_t oldEnd=base+size;if(end<=addr&&end>base)base=end;if(m->dst>addr&&m->dst<oldEnd)oldEnd=m->dst;size=oldEnd-base;}
   else if(state==5){uint64_t oldEnd=base+size;if(send<=addr&&send>base)base=send;if(m->src>addr&&m->src<oldEnd)oldEnd=m->src;size=oldEnd-base;}
  }pthread_mutex_unlock(&memory_lock);
  struct {uint64_t base,size;uint32_t state,attr,perm,ipc,device,pad;} info={base,size,state,attr,perm,0,0,0};
  if(r[0])memcpy((void *)(uintptr_t)r[0],&info,sizeof(info));r[0]=0;r[1]=0;return 0;
 }
 case 0x01:{size_t size=r[1];if(getenv("TOTK_MEM_LOG"))fprintf(stderr,"[totk-mem] SetHeapSize %#zx (image=%#llx alias=%#llx pool=%#llx)\n",size,(unsigned long long)runtime_image_bytes(),(unsigned long long)alias_bytes,(unsigned long long)APP_POOL);
  if(size>HEAP_CAP||size%0x200000||size+runtime_image_bytes()>APP_POOL){r[0]=0xd401;return r[0];}
  if(size>heap_size&&mprotect(heap+heap_size,size-heap_size,PROT_READ|PROT_WRITE))runtime_fail("commit heap");
  if(size<heap_size&&mprotect(heap+size,heap_size-size,PROT_NONE))runtime_fail("decommit heap");heap_size=size;r[0]=0;r[1]=(uintptr_t)heap;return 0;}
 case 0x0c: r[0]=0;r[1]=44;return 0;
 case 0x0e: r[0]=0;r[1]=0;r[2]=15;return 0;
 case 0x25: {uint64_t id;pthread_threadid_np(NULL,&id);r[0]=0;r[1]=id;return 0;}
 case 0x10:r[0]=0;return 0;
 case 0x26: {uint32_t result=0;if(r[1]&&r[2]>=4)memcpy(&result,(void *)(uintptr_t)r[1],4);fprintf(stderr,"[totk] guest Break reason=%llx result=%x\n",(unsigned long long)r[0],result);runtime_trace_guest(r[29],r[30]);if(r[0]&0x80000000ULL)return 0;runtime_fail("original SDK Break");}
 case 0x27: {size_t n=r[1];if(n>65536)runtime_fail("debug string too long");fwrite((void *)(uintptr_t)r[0],1,n,stderr);r[0]=0;return 0;}
 case 0x0b:{int64_t ns=(int64_t)r[0];if(ns>0){struct timespec t={ns/1000000000,ns%1000000000};nanosleep(&t,NULL);}r[0]=0;return 0;}
 default:fprintf(stderr,"[totk] unimplemented SVC 0x%x at %s+%#llx\n",num,module,(unsigned long long)offset);if(num==0x1f)fprintf(stderr,"[totk] named port %.12s\n",(const char *)(uintptr_t)r[1]);runtime_trace_guest(r[29],r[30]);runtime_fail("system service not implemented");return 0;
 }
}

/* ---------- Save State guest memory span enumeration & SVC mapping save/restore ---------- */
static void ss_emit_carved(dm_ss_mem_span_t *out, int *cnt, int max_spans, uintptr_t lo, uintptr_t hi, uint32_t kind) {
 if (lo >= hi || *cnt >= max_spans) return;
 typedef struct { uintptr_t a, b; } iv_t;
 iv_t list[512]; int n = 1;
 list[0] = (iv_t){lo, hi};
 for (unsigned k = 0; k < nstack_maps && n > 0; k++) {
  uintptr_t slo = (uintptr_t)((stack_maps[k].src + 0x3fffULL) & ~0x3fffULL);
  uintptr_t shi = (uintptr_t)((stack_maps[k].src + stack_maps[k].size) & ~0x3fffULL);
  if (shi <= slo) continue;
  for (int i = 0; i < n; ) {
   if (shi <= list[i].a || slo >= list[i].b) { i++; continue; }
   uintptr_t a = list[i].a, b = list[i].b;
   if (slo > a && shi < b) {
    list[i].b = slo;
    if (n < 512) list[n++] = (iv_t){shi, b};
    i++;
   } else if (slo > a) {
    list[i].b = slo; i++;
   } else if (shi < b) {
    list[i].a = shi; i++;
   } else {
    list[i] = list[--n];
   }
  }
 }
 for (int i = 0; i < n && *cnt < max_spans; i++) {
  if (list[i].b > list[i].a) out[(*cnt)++] = (dm_ss_mem_span_t){list[i].a, (size_t)(list[i].b - list[i].a), kind};
 }
}

int dm_svc_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans) {
 if (!out || max_spans <= 0) return 0;
 int cnt = 0;
 pthread_mutex_lock(&memory_lock);
 if (heap && heap_size > 0) {
  ss_emit_carved(out, &cnt, max_spans, (uintptr_t)heap, (uintptr_t)heap + heap_size, 2);
 }
 for (unsigned i = 0; i < nstack_maps && cnt < max_spans; i++) {
  uintptr_t lo = (uintptr_t)(stack_maps[i].dst & ~0x3fffULL);
  uintptr_t hi = (uintptr_t)((stack_maps[i].dst + stack_maps[i].size + 0x3fffULL) & ~0x3fffULL);
  if (hi > lo) out[cnt++] = (dm_ss_mem_span_t){lo, (size_t)(hi - lo), 3};
 }
 if (alias_space && alias_len > 0) {
  size_t host_pages = (size_t)(alias_len / 0x4000ULL);
  int in_run = 0;
  size_t run_lo = 0;
  for (size_t hp = 0; hp < host_pages; hp++) {
   size_t p = hp * 4;
   int mapped = alias_pages[p] | alias_pages[p + 1] | alias_pages[p + 2] | alias_pages[p + 3];
   if (mapped) {
    if (!in_run) { run_lo = hp; in_run = 1; }
   } else if (in_run) {
    ss_emit_carved(out, &cnt, max_spans, ALIAS_START + run_lo * 0x4000ULL, ALIAS_START + hp * 0x4000ULL, 4);
    in_run = 0;
   }
  }
  if (in_run) ss_emit_carved(out, &cnt, max_spans, ALIAS_START + run_lo * 0x4000ULL, ALIAS_START + host_pages * 0x4000ULL, 4);
 }
 /* Fixed-address guest main-thread stack (0x7240000000; mincore skips untouched pages) */
 if (g_main_stack && cnt < max_spans) {
  out[cnt++] = (dm_ss_mem_span_t){ (uintptr_t)g_main_stack, MAIN_STACK_SZ, 6 };
 }
 /* Fixed-address guest TLS/TLR + UserExc arena (0x7250000000; only up to high-water slot) */
 {
  uintptr_t tb = 0; size_t tsz = 0;
  dm_tls_arena_range(&tb, &tsz);
  if (tb && tsz && cnt < max_spans) {
   out[cnt++] = (dm_ss_mem_span_t){ tb, tsz, 7 };
  }
 }
 /* Host-owned CPU_NO_ACCESS physical NVN pools (totk_vpool.c) */
 {
  __attribute__((weak)) extern int totk_vpool_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans);
  if (totk_vpool_ss_enum_spans && cnt < max_spans) {
   int nv = totk_vpool_ss_enum_spans(out + cnt, max_spans - cnt);
   if (nv > 0) cnt += nv;
  }
 }
 pthread_mutex_unlock(&memory_lock);
 return cnt;
}

int dm_svc_ss_save(dm_ss_svc_state_t *out) {
 if (!out) return 0;
 memset(out, 0, sizeof *out);
 pthread_mutex_lock(&memory_lock);
 out->heap_size = heap_size;
 out->alias_bytes = alias_bytes;
 out->nstack_maps = nstack_maps;
 if (nstack_maps > 0) {
  out->stack_maps_bytes = (size_t)nstack_maps * sizeof(StackMap);
  out->stack_maps_copy = malloc(out->stack_maps_bytes);
  if (!out->stack_maps_copy) { pthread_mutex_unlock(&memory_lock); return 0; }
  memcpy(out->stack_maps_copy, stack_maps, out->stack_maps_bytes);
 }
 if (alias_space && alias_len > 0) {
  size_t total_4k = (size_t)(alias_len / 4096ULL);
  size_t hi = 0;
  for (size_t i = total_4k; i > 0; i--) {
   if (alias_pages[i - 1] || alias_stale[i - 1]) { hi = i; break; }
  }
  if (hi > 0) {
   size_t words = (hi + 63) / 64;
   out->alias_page_count = (uint32_t)hi;
   out->alias_pages_bits = calloc(words, sizeof(uint64_t));
   out->alias_stale_bits = calloc(words, sizeof(uint64_t));
   if (!out->alias_pages_bits || !out->alias_stale_bits) {
    pthread_mutex_unlock(&memory_lock);
    dm_svc_ss_free(out);
    return 0;
   }
   for (size_t i = 0; i < hi; i++) {
    if (alias_pages[i]) out->alias_pages_bits[i >> 6] |= UINT64_C(1) << (i & 63);
    if (alias_stale[i]) out->alias_stale_bits[i >> 6] |= UINT64_C(1) << (i & 63);
   }
  }
 }
 pthread_mutex_unlock(&memory_lock);
 return 1;
}

int dm_svc_ss_restore(const dm_ss_svc_state_t *st) {
 if (!st) return 0;
 pthread_mutex_lock(&memory_lock);

 /* 1. Unprotect any currently-protected moved-stack sources before reconciling heap & alias */
 for (unsigned i = 0; i < nstack_maps; i++) {
  uint64_t slo = (stack_maps[i].src + 0x3fffULL) & ~0x3fffULL;
  uint64_t shi = (stack_maps[i].src + stack_maps[i].size) & ~0x3fffULL;
  if (shi > slo) mprotect((void *)(uintptr_t)slo, (size_t)(shi - slo), PROT_READ | PROT_WRITE);
 }

 /* 2. Reconcile guest heap permissions [0, st->heap_size) */
 if (heap) {
  if (st->heap_size > heap_size) {
   if (mprotect(heap + heap_size, st->heap_size - heap_size, PROT_READ | PROT_WRITE))
    fprintf(stderr, "[totk-ss] heap mprotect grow %#zx -> %#zx failed\n", heap_size, st->heap_size);
  } else if (heap_size > st->heap_size) {
   mprotect(heap + st->heap_size, heap_size - st->heap_size, PROT_NONE);
  }
  heap_size = st->heap_size;
 }

 /* 3. Reconcile alias_pages / alias_stale & host 16 KiB page protections */
 if (alias_space && alias_len > 0) {
  size_t total_4k = (size_t)(alias_len / 4096ULL);
  size_t cur_hi = 0;
  for (size_t i = total_4k; i > 0; i--) {
   if (alias_pages[i - 1] || alias_stale[i - 1]) { cur_hi = i; break; }
  }
  size_t max_4k = cur_hi > st->alias_page_count ? cur_hi : st->alias_page_count;
  if (max_4k > total_4k) max_4k = total_4k;
  size_t host_pages = (max_4k + 3) / 4;
  for (size_t hp = 0; hp < host_pages; hp++) {
   size_t p0 = hp * 4;
   int have = 0, want = 0;
   for (size_t sub = 0; sub < 4 && p0 + sub < max_4k; sub++) {
    size_t idx = p0 + sub;
    if (alias_pages[idx]) have = 1;
    if (idx < st->alias_page_count && st->alias_pages_bits && ((st->alias_pages_bits[idx >> 6] >> (idx & 63)) & 1u)) want = 1;
   }
   void *pg_addr = alias_space + hp * 0x4000ULL;
   if (want && !have) mprotect(pg_addr, 0x4000, PROT_READ | PROT_WRITE);
   else if (!want && have) mmap(pg_addr, 0x4000, PROT_NONE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
  }
  for (size_t i = 0; i < max_4k; i++) {
   if (i < st->alias_page_count && st->alias_pages_bits) {
    alias_pages[i] = (unsigned char)((st->alias_pages_bits[i >> 6] >> (i & 63)) & 1u);
    alias_stale[i] = st->alias_stale_bits ? (unsigned char)((st->alias_stale_bits[i >> 6] >> (i & 63)) & 1u) : 0;
   } else {
    alias_pages[i] = 0;
    alias_stale[i] = 0;
   }
  }
  alias_bytes = st->alias_bytes;
 }

 /* 4. Reconcile stack_maps: decommit post-snapshot destinations, restore snapshot destinations RW & sources PROT_NONE */
 const StackMap *smaps = (const StackMap *)st->stack_maps_copy;
 for (unsigned i = 0; i < nstack_maps; i++) {
  uint64_t lo = stack_maps[i].dst & ~0x3fffULL;
  uint64_t hi = (stack_maps[i].dst + stack_maps[i].size + 0x3fffULL) & ~0x3fffULL;
  for (uint64_t page = lo; page < hi; page += 0x4000) {
   int used = 0;
   for (unsigned j = 0; j < st->nstack_maps && smaps; j++) {
    if (overlaps(page, 0x4000, smaps[j].dst, smaps[j].size)) { used = 1; break; }
   }
   if (!used) mprotect((void *)(uintptr_t)page, 0x4000, PROT_NONE);
  }
 }
 if (st->nstack_maps <= 4096) {
  if (st->nstack_maps && smaps) memcpy(stack_maps, smaps, st->stack_maps_bytes);
  nstack_maps = st->nstack_maps;
 }
 for (unsigned i = 0; i < nstack_maps; i++) {
  uint64_t lo = stack_maps[i].dst & ~0x3fffULL;
  uint64_t hi = (stack_maps[i].dst + stack_maps[i].size + 0x3fffULL) & ~0x3fffULL;
  if (hi > lo) mprotect((void *)(uintptr_t)lo, (size_t)(hi - lo), PROT_READ | PROT_WRITE);
  uint64_t slo = (stack_maps[i].src + 0x3fffULL) & ~0x3fffULL;
  uint64_t shi = (stack_maps[i].src + stack_maps[i].size) & ~0x3fffULL;
  if (shi > slo) mprotect((void *)(uintptr_t)slo, (size_t)(shi - slo), PROT_NONE);
 }

 pthread_mutex_unlock(&memory_lock);
 return 1;
}

void dm_svc_ss_free(dm_ss_svc_state_t *st) {
 if (!st) return;
 free(st->stack_maps_copy);
 free(st->alias_pages_bits);
 free(st->alias_stale_bits);
 memset(st, 0, sizeof *st);
}
