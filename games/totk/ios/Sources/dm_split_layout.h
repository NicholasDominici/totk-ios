// Where the TOTK iOS front end puts the game's picture and the touch controls: a
// pure function of the view's bounds, its safe area and an iPhone Duo's fold
// (UIKit's division region, iOS 27.1). Ported from nxnative e2fadf22 (DmLayout.h)
// through the Odyssey port (45998cb). The picture area is not fitted to 16:9: the
// live narrow camera/HUD follows the area's own aspect (1:1 through 16:9), and the
// prepared 4:3 pair fits inside an area outside that range.
//
// Landscape keeps the overlay (controls over a full-screen picture) unless the
// hinge is half open over a horizontal fold. Portrait, and a half-open Duo with
// a horizontal fold, put the picture in the upper area and every control in the
// lower one ("DS mode"). Game-free tests: games/totk/tests/test_split_layout.c.
#pragma once
#include <math.h>
#include "dm_display_geometry.h"

typedef struct { double top, left, bottom, right; } dm_split_insets;
typedef struct {
    int valid, separated, folded;
    dm_display_rect picture, controls;          // view coordinates
    dm_split_insets picture_insets, controls_insets;   // safe insets inside each rect
} dm_split_layout;

// iPhone Duo folded cover display in landscape (~678x466 pt): distinct from standard
// wide phones (width >= 844 or height <= 390), iPads (width >= 1024), and Duo inner display (951x669).
static inline int dm_split_is_duo_cover_landscape(double width, double height) {
    return isfinite(width) && isfinite(height) && width > height && width >= 600 && width < 760 && height >= 430 && height < 520;
}

// A Duo in portrait keeps only the top inset for the game and its controls: the
// side and bottom insets there belong to the system sidebar and fold, not to a
// cutout (upstream dm_game_safe_insets).
static inline dm_split_insets dm_split_game_insets(double width, double height, dm_split_insets i, int duo) {
    return duo && height > width ? (dm_split_insets){i.top, 0, 0, 0} : i;
}

// The fold as a horizontal band across the view, clipped to it; width 0 when
// the region is missing, vertical, too short, or touches the top/bottom edge.
// Zero-height inactive folds are kept (UIKit reports them during handoff).
static inline dm_display_rect dm_split_horizontal_division(double width, double height, dm_display_rect d) {
    dm_display_rect none = {0, 0, 0, 0};
    if (!isfinite(d.x) || !isfinite(d.y) || !isfinite(d.width) || !isfinite(d.height) || d.width <= d.height) return none;
    double x = fmax(0, d.x), y = fmax(0, d.y), right = fmin(width, d.x + d.width), bottom = fmin(height, d.y + d.height);
    if (right - x < width * 0.9 || bottom < y || y <= 0 || bottom >= height) return none;
    return (dm_display_rect){x, y, right - x, bottom - y};
}

static inline dm_split_insets dm_split_sanitize(double width, double height, dm_split_insets i) {
    i.top = isfinite(i.top) ? fmax(0, fmin(i.top, height)) : 0;
    i.bottom = isfinite(i.bottom) ? fmax(0, fmin(i.bottom, height - i.top)) : 0;
    i.left = isfinite(i.left) ? fmax(0, fmin(i.left, width)) : 0;
    i.right = isfinite(i.right) ? fmax(0, fmin(i.right, width - i.left)) : 0;
    return i;
}

// insets: the view's safe area. duo: the view belongs to a Duo (hinge reported
// or a division region present). partially_open: the hinge is half open.
// has_division / division: UIKit's division region in view coordinates.
static inline dm_split_layout dm_split_make(double width, double height, dm_split_insets insets, int duo,
                                            int partially_open, int has_division, dm_display_rect division) {
    dm_split_layout l = {0};
    if (!isfinite(width) || !isfinite(height) || width <= 0 || height <= 0) return l;
    insets = dm_split_sanitize(width, height, insets);
    l.valid = 1;
    l.picture = l.controls = (dm_display_rect){0, 0, width, height};
    l.picture_insets = l.controls_insets = insets;
    dm_display_rect fold = has_division ? dm_split_horizontal_division(width, height, division) : (dm_display_rect){0, 0, 0, 0};
    int portrait = height > width, folded = fold.width > 0;
    if (!portrait && (!partially_open || !folded)) return l;
    if (!folded) fold = (dm_display_rect){0, height / 2, width, 0};
    dm_split_insets g = dm_split_game_insets(width, height, insets, duo);
    double safe_x = g.left, safe_y = g.top, safe_w = width - g.left - g.right, safe_bottom = height - g.bottom;
    dm_display_rect upper = {safe_x, safe_y, safe_w, fold.y - safe_y};
    dm_display_rect lower = {0, fold.y + fold.height, width, height - (fold.y + fold.height)};
    if (upper.height <= 0 || upper.width <= 0 || lower.height <= 0 || safe_bottom <= lower.y) return l;
    l.separated = 1;
    l.picture = upper;
    l.picture_insets = (dm_split_insets){0, 0, 0, 0};   // the upper area is already inside the safe area
    l.controls = lower;
    l.controls_insets = dm_split_sanitize(lower.width, lower.height,
        (dm_split_insets){fmax(0, g.top - lower.y), g.left, g.bottom, g.right});
    return l;
}

// Folded Duo cover display: keep picture_insets untouched (game HUD/FPS still respect safe areas),
// while dropping side and bottom insets on controls so the folded gamepad hugs the edges identically
// to unfolded vertical DS mode.
static inline dm_split_layout dm_split_apply_folded(dm_split_layout l, int folded) {
    if (!l.valid) return l;
    l.folded = folded ? 1 : 0;
    if (l.folded) {
        l.controls_insets.left = 0;
        l.controls_insets.right = 0;
        l.controls_insets.bottom = 0;
    }
    return l;
}

static inline int dm_split_equal(dm_split_layout a, dm_split_layout b) {
#define DM_SPLIT_R(r) (a.r.x == b.r.x && a.r.y == b.r.y && a.r.width == b.r.width && a.r.height == b.r.height)
#define DM_SPLIT_I(i) (a.i.top == b.i.top && a.i.left == b.i.left && a.i.bottom == b.i.bottom && a.i.right == b.i.right)
    return a.valid == b.valid && a.separated == b.separated && a.folded == b.folded && DM_SPLIT_R(picture) && DM_SPLIT_R(controls) &&
        DM_SPLIT_I(picture_insets) && DM_SPLIT_I(controls_insets);
#undef DM_SPLIT_R
#undef DM_SPLIT_I
}
