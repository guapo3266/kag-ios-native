#include "DieselGestures.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <limits>

#include "DieselVM.h"

namespace diesel {

void DieselGestures::reset(DieselVM &vm) {
    events_.clear();
    mode_ = Idle;
    steps_ = 0;
    grace_ = 0;
    vm.cancelPointer();
}

bool DieselGestures::submit(DieselVM &vm, const std::vector<Contact> &c, float height, double time) {
    const auto ended = [](const Contact &p) { return p.canvas.phase >= 3; };
    bool last = std::all_of(c.begin(), c.end(), ended);
    if (c.empty() || c.size() > 2 || std::any_of(c.begin(), c.end(), [](const Contact &p) {
            return p.canvas.phase == 4;
        })) {
        reset(vm);
        mode_ = last ? Idle : Consumed;
        return false;
    }
    const auto &a = c.front();
    auto moved = [](const Contact &p, const Contact &start) {
        return std::hypot(p.x - start.x, p.y - start.y);
    };
    if (mode_ == Idle) {
        if (c.size() == 2 && (c[0].canvas.phase == 0 || c[1].canvas.phase == 0)) {
            tap_ = true;
            mode_ = Pair;
            began_ = time;
            first_ = c[0];
            second_ = c[1];
            wheelY_ = 0;
        } else if (c.size() == 1 && a.canvas.phase == 0) {
            first_ = a;
            began_ = time;
            mode_ = Single;
            steps_ = 0;
            // Queue a cursor-only frame, then DOWN at the original position. Never
            // overwrite the press with a coalesced move or a sub-frame release.
            auto hover = a.canvas;
            hover.phase = -1;
            events_.push_back(hover);
            events_.push_back(a.canvas);
            grace_ = 0.045;
        }
    }
    bool menu = false;
    if (mode_ == Single && c.size() == 2) {
        const Contact &p1 = c[0].canvas.id == first_.canvas.id ? c[0] : c[1];
        const Contact &p2 = (&p1 == &c[0]) ? c[1] : c[0];
        reset(vm);
        tap_ = time - began_ < 0.35 && moved(p1, first_) < 14;
        mode_ = Pair;
        began_ = time;
        first_ = p1;
        second_ = p2;
        wheelY_ = 0;
    }
    if (mode_ == Single) {
        menu = first_.y < height * 0.2f && a.y - first_.y >= 90 && std::abs(a.x - first_.x) < 60;
        if (a.canvas.phase == 1 || ended(a)) {
            if (ended(a) || moved(a, first_) >= 5) grace_ = 0;
            if (!events_.empty() && events_.back().phase == 1 && !ended(a)) events_.pop_back();
            events_.push_back(a.canvas);
        }
    } else if (mode_ == TapEnding) {
        const auto &start = a.canvas.id == first_.canvas.id ? first_ : second_;
        if (c.size() != 1 || moved(a, start) >= 14) mode_ = Consumed;
        else if (last && time - began_ < 0.6) vm.rightClick(first_.canvas.x, first_.canvas.y);
    } else if (mode_ == Pair || mode_ == Wheel) {
        if (c.size() < 2) {
            mode_ = Consumed;
        } else {
            const bool direct = c[0].canvas.id == first_.canvas.id ||
                                (c[1].canvas.id != first_.canvas.id && c[1].canvas.id == second_.canvas.id);
            const Contact &p1 = direct ? c[0] : c[1];
            const Contact &p2 = direct ? c[1] : c[0];
            const float dy1 = p1.y - first_.y, dy2 = p2.y - second_.y;
            const float dy = (dy1 + dy2) * 0.5f;
            const float dx = (p1.x - first_.x + p2.x - second_.x) * 0.5f;
            const bool lifting = ended(p1) || ended(p2);
            const double age = time - began_;
            tap_ = tap_ && moved(p1, first_) < 14 && moved(p2, second_) < 14;
            // Two fingers never open the menu (one finger from the top edge does): vertical motion
            // scrolls at once, in both directions. Fingers moving apart vertically is a pinch, not a scroll.
            const bool pinch = dy1 * dy2 < 0 && std::min(std::abs(dy1), std::abs(dy2)) >= 8;
            if (mode_ == Wheel || (std::abs(dy) > std::abs(dx) && !pinch)) {
                constexpr float pointsPerStep = 22;
                int steps = static_cast<int>((wheelY_ - dy) / pointsPerStep);
                if (steps) {
                    mode_ = Wheel;
                    wheelY_ -= steps * pointsPerStep;
                    steps_ = std::clamp(steps_ + steps, -8, 8);
                }
            }
            if (lifting) {
                mode_ = mode_ == Pair && tap_ && age < 0.6 ? TapEnding : Consumed;
                if (last && mode_ == TapEnding) vm.rightClick(first_.canvas.x, first_.canvas.y);
            }
        }
    }
    if (menu) {
        reset(vm);
        mode_ = Consumed;
    }
    if (last) mode_ = Idle;
    return menu;
}

void DieselGestures::advance(DieselVM &vm, double seconds) {
    if (steps_) {
        int direction = steps_ > 0 ? 1 : -1;
        vm.setMouse(vm.input().cursorX, vm.input().cursorY, vm.input().left, vm.input().right,
                    static_cast<float>(direction));
        steps_ -= direction;
    }
    if (events_.empty()) return;
    auto point = events_.front();
    grace_ -= seconds;
    if (point.phase == 0 && grace_ > 0) return;
    events_.pop_front();
    // Drive the VM through a single pointer channel (mouse) instead of emitting
    // both mouse and touch simultaneously: scripts that accept either
    // isMouseDownL() or isTouchUp() otherwise trigger twice on one tap (press
    // and release), skipping multiple dialogue lines.
    vm.setMouse(point.x, point.y, point.phase >= 0 && point.phase < 3, false, 0);
}

}  // namespace diesel
