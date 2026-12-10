// Copyright (c) 2026 Vladimir Novikov. All rights reserved. Test-only negative control.
#include <cstdlib>
#include <pthread.h>
#include <unistd.h>
static void* volatile escaped;
extern "C" __attribute__((visibility("default"))) void MetaxyTestForbiddenCalls() {
    void* first=malloc(8); escaped=first;
    void* second=calloc(2,8); escaped=second;
    first=realloc(first,32); escaped=first;
    free(first); free(second);
    pthread_mutex_t mutex=PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mutex); pthread_mutex_unlock(&mutex);
    if(pthread_mutex_trylock(&mutex)==0) pthread_mutex_unlock(&mutex);
    pthread_mutex_destroy(&mutex);
    write(-1,"",0); sleep(0); usleep(0);
}
