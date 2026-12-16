#ifndef DIESEL_GESTURES_H
#define DIESEL_GESTURES_H

#include <deque>
#include <vector>

#include "DieselTypes.h"

namespace diesel {

class DieselVM;

// UIKit sends all contacts, including those ending in this event. Distances for gesture
// recognition are in view points, independent of the game's resolution and letterboxing.
struct Contact {
    TouchPoint canvas;
    float x, y;
};

class DieselGestures {
public:
    // True when the native menu should open (one-finger swipe down from the top edge).
    // Time is monotonic, in seconds.
    bool submit(DieselVM &vm, const std::vector<Contact> &contacts, float viewHeight, double time);
    void advance(DieselVM &vm, double seconds);  // exactly once before tick()
    void reset(DieselVM &vm);

private:
    enum Mode { Idle, Single, Pair, Wheel, TapEnding, Consumed };
    Mode mode_ = Idle;
    Contact first_{}, second_{};
    double began_ = 0;
    bool tap_ = false;
    float wheelY_ = 0;
    int steps_ = 0;
    double grace_ = 0;
    std::deque<TouchPoint> events_;
};

}  // namespace diesel
#endif
