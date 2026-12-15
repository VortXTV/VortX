#pragma once
#include <stdbool.h>

typedef struct NVPlayer NVPlayer;

typedef struct {
    int starts, loads, restarts, ends, seeks, frames;
    double position, duration;
    bool buffering;
} NVState;

NVPlayer *nvCreate(bool smallCache);
void nvDestroy(NVPlayer *player);
bool nvPoll(NVPlayer *player, NVState *state);
bool nvStillReading(NVPlayer *player);
bool nvReplace(NVPlayer *player, const char *loopbackURL);
bool nvSeek(NVPlayer *player, double seconds);
