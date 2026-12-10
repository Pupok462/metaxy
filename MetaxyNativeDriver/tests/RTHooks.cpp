// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Test-only dyld interposer.
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <pthread.h>
#include <unistd.h>
static thread_local bool onRT=false;
static std::atomic<uint64_t> violations{0};
static void hit(){if(onRT)violations.fetch_add(1);}
extern "C" __attribute__((visibility("default"))) void MetaxyRTGuard(bool value){onRT=value;}
extern "C" __attribute__((visibility("default"))) uint64_t MetaxyRTCount(){return violations.load();}
extern "C" __attribute__((visibility("default"))) void MetaxyRTReset(){violations.store(0);}
static void* checkedMalloc(size_t n){hit();return malloc(n);}
static void* checkedCalloc(size_t a,size_t b){hit();return calloc(a,b);}
static void* checkedRealloc(void* p,size_t n){hit();return realloc(p,n);}
static void checkedFree(void* p){hit();free(p);}
static int checkedLock(pthread_mutex_t* p){hit();return pthread_mutex_lock(p);}
static int checkedTryLock(pthread_mutex_t* p){hit();return pthread_mutex_trylock(p);}
static ssize_t checkedWrite(int fd,const void* p,size_t n){hit();return write(fd,p,n);}
static unsigned checkedSleep(unsigned n){hit();return sleep(n);}
static int checkedUSleep(useconds_t n){hit();return usleep(n);}
#define INTERPOSE(newf,oldf) __attribute__((used,section("__DATA,__interpose"))) static const struct {const void* replacement;const void* original;} interpose_##oldf={(const void*)&newf,(const void*)&oldf};
INTERPOSE(checkedMalloc,malloc) INTERPOSE(checkedCalloc,calloc) INTERPOSE(checkedRealloc,realloc) INTERPOSE(checkedFree,free)
INTERPOSE(checkedLock,pthread_mutex_lock) INTERPOSE(checkedTryLock,pthread_mutex_trylock) INTERPOSE(checkedWrite,write)
INTERPOSE(checkedSleep,sleep) INTERPOSE(checkedUSleep,usleep)
