// TOTK picture-above-controls split ("DS mode", nxnative e2fadf22 via Odyssey 45998cb): pure geometry with
// the iPhone Duo's measured inner and cover display sizes and the division region
// UIKit reported on a physical Duo for a half-folded portrait scene.
#include "../ios/Sources/dm_split_layout.h"
#include <assert.h>
#include <stdio.h>
static int near(double a, double b) { return fabs(a - b) < 1e-9; }
static int same(dm_display_rect r, double x, double y, double w, double h) { return near(r.x, x) && near(r.y, y) && near(r.width, w) && near(r.height, h); }
static const dm_display_rect none = {0, 0, 0, 0};
int main(void) {
    unsigned checks = 0;
#define CHECK(c) do { assert(c); ++checks; } while (0)
    // Half-folded Duo, portrait inner display (669x951), as logged on the device:
    // divisions {{0, 455.5}, {669, 40}}, hinge half open.
    dm_display_rect fold = {0, 455.5, 669, 40};
    dm_split_layout l = dm_split_make(669, 951, (dm_split_insets){0, 0, 0, 0}, 1, 1, 1, fold);
    CHECK(l.valid && l.separated);
    CHECK(same(l.picture, 0, 0, 669, 455.5));
    CHECK(same(l.controls, 0, 495.5, 669, 455.5));
    double aspect = l.picture.width / l.picture.height;
    CHECK(aspect > 1.46 && aspect < 1.47 && aspect >= 1 && aspect <= 16.0 / 9);   // the live camera/HUD range
    // The Duo's portrait side and bottom insets (sidebar, fold) are dropped; the top inset stays.
    l = dm_split_make(669, 951, (dm_split_insets){12, 9, 20, 9}, 1, 1, 1, fold);
    CHECK(l.separated && same(l.picture, 0, 12, 669, 443.5) && same(l.controls, 0, 495.5, 669, 455.5));
    CHECK(near(l.picture_insets.top, 0) && near(l.picture_insets.left, 0));
    CHECK(near(l.controls_insets.top, 0) && near(l.controls_insets.left, 0) && near(l.controls_insets.bottom, 0));
    // Fully open portrait (no fold reported): the split falls at the middle.
    l = dm_split_make(669, 951, (dm_split_insets){0, 0, 0, 0}, 1, 0, 1, (dm_display_rect){0, 475.5, 669, 0});
    CHECK(l.separated && same(l.picture, 0, 0, 669, 475.5) && same(l.controls, 0, 475.5, 669, 475.5));
    l = dm_split_make(669, 951, (dm_split_insets){0, 0, 0, 0}, 0, 0, 0, none);
    CHECK(l.separated && same(l.picture, 0, 0, 669, 475.5));
    // A non-Duo portrait view keeps its side insets in both halves.
    l = dm_split_make(440, 956, (dm_split_insets){62, 10, 20, 10}, 0, 0, 0, none);
    CHECK(l.separated && same(l.picture, 10, 62, 420, 416) && same(l.controls, 0, 478, 440, 478));
    CHECK(near(l.controls_insets.left, 10) && near(l.controls_insets.right, 10) && near(l.controls_insets.bottom, 20));
    // Landscape keeps the overlay: inner and cover display, open or half open with
    // the (vertical) fold of a landscape scene, and a half-open fold with no region.
    const double land[][2] = {{951, 669}, {678, 466}, {956, 440}, {1376, 1032}};
    for (unsigned n = 0; n < sizeof land / sizeof *land; n++) {
        double w = land[n][0], h = land[n][1];
        dm_split_insets in = {0, 20, 21, 59};
        for (int open = 0; open < 2; open++) {
            l = dm_split_make(w, h, in, 1, open, 1, (dm_display_rect){w / 2 - 20, 0, 40, h});
            CHECK(l.valid && !l.separated && same(l.picture, 0, 0, w, h) && same(l.controls, 0, 0, w, h));
            CHECK(near(l.picture_insets.right, 59) && near(l.controls_insets.left, 20));
            l = dm_split_make(w, h, in, 1, open, 0, none);
            CHECK(!l.separated);
        }
        // A half-open Duo whose fold crosses a landscape scene horizontally splits.
        l = dm_split_make(w, h, (dm_split_insets){0, 0, 0, 0}, 1, 1, 1, (dm_display_rect){0, h / 2 - 10, w, 20});
        CHECK(l.separated && same(l.picture, 0, 0, w, h / 2 - 10) && same(l.controls, 0, h / 2 + 10, w, h / 2 - 10));
        l = dm_split_make(w, h, (dm_split_insets){0, 0, 0, 0}, 1, 0, 1, (dm_display_rect){0, h / 2 - 10, w, 20});
        CHECK(!l.separated);   // open flat: overlay
    }
    // Division regions that cannot split: short, at an edge, vertical, not finite.
    CHECK(dm_split_horizontal_division(669, 951, (dm_display_rect){0, 455.5, 500, 40}).width == 0);
    CHECK(dm_split_horizontal_division(669, 951, (dm_display_rect){0, 0, 669, 40}).width == 0);
    CHECK(dm_split_horizontal_division(669, 951, (dm_display_rect){0, 920, 669, 40}).width == 0);
    CHECK(dm_split_horizontal_division(669, 951, (dm_display_rect){300, 0, 40, 951}).width == 0);
    CHECK(dm_split_horizontal_division(669, 951, (dm_display_rect){NAN, 455.5, 669, 40}).width == 0);
    CHECK(same(dm_split_horizontal_division(669, 951, (dm_display_rect){-10, 455.5, 700, 40}), 0, 455.5, 669, 40));
    // A top inset reaching the fold leaves no picture: overlay.
    CHECK(!dm_split_make(669, 951, (dm_split_insets){470, 0, 0, 0}, 1, 1, 1, fold).separated);
    // Invalid intermediate bounds are rejected; insets are clamped.
    CHECK(!dm_split_make(0, 951, (dm_split_insets){0}, 1, 1, 1, fold).valid);
    CHECK(!dm_split_make(NAN, 951, (dm_split_insets){0}, 1, 1, 1, fold).valid);
    CHECK(!dm_split_make(669, INFINITY, (dm_split_insets){0}, 1, 1, 1, fold).valid);
    l = dm_split_make(951, 669, (dm_split_insets){NAN, -4, 2000, 5}, 0, 0, 0, none);
    CHECK(l.valid && near(l.picture_insets.top, 0) && near(l.picture_insets.left, 0) && near(l.picture_insets.bottom, 669));
    // Repeated fold / unfold / rotate sequences give identical layouts each time.
    dm_split_layout first[4];
    for (int loop = 0; loop < 20; loop++) {
        dm_split_layout s[4] = {
            dm_split_make(669, 951, (dm_split_insets){0}, 1, 1, 1, fold),
            dm_split_make(951, 669, (dm_split_insets){0, 0, 0, 59}, 1, 0, 1, (dm_display_rect){455.5, 0, 40, 669}),
            dm_split_make(678, 466, (dm_split_insets){0, 47, 21, 47}, 0, 0, 0, none),
            dm_split_make(466, 678, (dm_split_insets){47, 0, 34, 0}, 0, 0, 0, none),
        };
        for (int i = 0; i < 4; i++) {
            if (!loop) first[i] = s[i];
            CHECK(dm_split_equal(s[i], first[i]));
            CHECK(s[i].picture.x >= 0 && s[i].picture.y >= 0 && s[i].controls.y + s[i].controls.height <= (i == 1 || i == 2 ? (i == 1 ? 669 : 466) : (i ? 678 : 951)) + 1e-9);
        }
        CHECK(first[0].separated && !first[1].separated && !first[2].separated && first[3].separated);
        CHECK(!dm_split_equal(first[0], first[1]));
    }
    // TOTK's live narrow profile: the split picture area is inside 1:1..16:9, so it
    // drives the adapted camera/HUD; a portrait view without a fold may not be.
    l = dm_split_make(669, 951, (dm_split_insets){0, 0, 0, 0}, 1, 1, 1, fold);
    CHECK(l.picture.width / l.picture.height >= 1.43 && l.picture.width / l.picture.height <= 1.47);
    // Folded Duo cover display (678x466): controls drop left/right/bottom insets to hug edges
    // like unfolded vertical, while picture_insets keep the safe area for the game HUD/FPS.
    CHECK(dm_split_is_duo_cover_landscape(678, 466));
    CHECK(!dm_split_is_duo_cover_landscape(951, 669) && !dm_split_is_duo_cover_landscape(956, 440) && !dm_split_is_duo_cover_landscape(667, 375));
    dm_split_layout folded = dm_split_apply_folded(dm_split_make(678, 466, (dm_split_insets){0, 84, 34, 0}, 0, 0, 0, none), 1);
    CHECK(folded.valid && !folded.separated && folded.folded);
    CHECK(near(folded.picture_insets.left, 84) && near(folded.picture_insets.bottom, 34));
    CHECK(near(folded.controls_insets.top, 0) && near(folded.controls_insets.left, 0) && near(folded.controls_insets.bottom, 0) && near(folded.controls_insets.right, 0));
    printf("PASS: %u split layout checks (Duo half-folded portrait, overlay landscape, fold regions, invalid bounds)\n", checks);
    return 0;
}
