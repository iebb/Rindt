#ifndef RindtVoice_h
#define RindtVoice_h
#include <stdint.h>
int64_t RindtStart(const char *configuration);
int64_t RindtStartMedia(const char *configuration);
int RindtCommand(int64_t handle, const char *body);
char *RindtPoll(int64_t handle);
void RindtStop(int64_t handle);
void RindtFree(char *value);
#endif
