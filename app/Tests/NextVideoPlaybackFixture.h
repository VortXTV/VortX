#pragma once
#include <stdbool.h>

typedef struct NVPlayer NVPlayer;

typedef struct {
    int starts, loads, restarts, ends, seeks, frames;
    double position, duration;
    bool buffering;
} NVState;

NVPlayer *nvCreate(bool smallCache, bool uhd);
void nvDestroy(NVPlayer *player);
bool nvPoll(NVPlayer *player, NVState *state);
bool nvStillReading(NVPlayer *player);
bool nvReplace(NVPlayer *player, const char *loopbackURL, const char *fileOptions);
bool nvHasAudio(NVPlayer *player, const char *language);
bool nvNewTitle(NVPlayer *player);
bool nvSeek(NVPlayer *player, double seconds);
