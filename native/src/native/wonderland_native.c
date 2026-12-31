/*
 * The layout build and solve and the draw walk, in C.
 *
 * Direct translations of Screen:fromElement's build (build, add, sizeToRun, pushChildren,
 * applyOver, lighten) and solveTree in wonderland's src/layout.lua, and of generateNodeQuads in
 * src/plugin/ui.lua: the same order of operations and the same arithmetic, so the nodes, records,
 * bars, boxes and quads come out bit-for-bit the same. Every FFI field access is a call into C
 * from the interpreter, which is where the JIT is absent (iOS, BEAT_INTERP=1), and even compiled
 * the Lua walks are slower and keep leaving their traces.
 *
 * No memory is allocated here: the node, bar, record and scratch arrays are the screen's
 * own, the elements and styles are the arenas', and the layout check in src/init.lua
 * refuses to use this library if the two sides' struct definitions ever disagree.
 */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef _WIN32
#define EXPORT __declspec(dllexport)
#else
#define EXPORT __attribute__((visibility("default")))
#endif

// The parts of wonderland's layout.lua cdef the solver touches. Kept field-for-field and
// type-for-type in the same order as the cdef; src/init.lua compares every field it uses,
// and both struct sizes, against ffi.sizeof/ffi.offsetof at load.
typedef struct {
	double wantWidth, wantHeight;
	uint8_t bgR, bgG, bgB, bgA;
	uint8_t borderR, borderG, borderB, borderA;
	uint16_t u0, v0, u1, v1;
	int32_t gap, zIndex;
	int32_t paddingTop, paddingRight, paddingBottom, paddingLeft;
	int32_t marginTop, marginRight, marginBottom, marginLeft;
	int32_t top, left, right, bottom;
	int32_t borderTop, borderRight, borderBottom, borderLeft;
	uint8_t fgR, fgG, fgB, fgA;
	uint32_t texture, font;
	float bright;
	float radius;
	float blur;
	int32_t shadowX, shadowY;
	int32_t shadowBlur;
	uint8_t shadowR, shadowG, shadowB, shadowA;
	uint32_t styleFlags;
	uint8_t widthUnit, heightUnit, direction, align, justify, position, visible, paint;

	uint32_t fontFamily;
	float fontSize;
	uint32_t fontWeight;
	uint8_t fontItalic, ellipsis;

	uint32_t style;
	uint32_t scrolls;
	double scroll;
	uint32_t run;
	uint32_t runId;
	uint32_t element;
	uint32_t thumb;

	double x, y;
	double width, height;
	uint32_t firstChild, childCount;
} wl_node;

// The style an element was styled with, as style.lua's arena holds it. Only the prefix up
// to barWidth is a node's, by one copy; the bar fields are read for a box that scrolls.
typedef struct {
	double wantWidth, wantHeight;
	uint8_t bgR, bgG, bgB, bgA;
	uint8_t borderR, borderG, borderB, borderA;
	uint16_t u0, v0, u1, v1;
	int32_t gap, zIndex;
	int32_t paddingTop, paddingRight, paddingBottom, paddingLeft;
	int32_t marginTop, marginRight, marginBottom, marginLeft;
	int32_t top, left, right, bottom;
	int32_t borderTop, borderRight, borderBottom, borderLeft;
	uint8_t fgR, fgG, fgB, fgA;
	uint32_t texture, font;
	float bright;
	float radius;
	float blur;
	int32_t shadowX, shadowY;
	int32_t shadowBlur;
	uint8_t shadowR, shadowG, shadowB, shadowA;
	uint32_t flags;
	uint8_t widthUnit, heightUnit, direction, align, justify, position, visible, paint;

	uint32_t fontFamily;
	float fontSize;
	uint32_t fontWeight;
	uint8_t fontItalic, ellipsis;

	int32_t barWidth, barLeast, barEnds;
	uint8_t barR, barG, barB, barA;
} wl_style;

// One element, as element.lua's arena holds it. The build reads only these fields, but the
// whole struct is checked at load: an element pointer is handed out by its block.
typedef struct {
	uint32_t baseStyle, hoverStyle, activeStyle, focusStyle;
	uint32_t text, name, inputValue;
	uint32_t run;
	uint32_t valueRun;
	uint32_t childFirst, childLast, childCount, nextSibling;
	uint32_t onclick, onmousemove, onmousedown, onmouseup, ondblclick, oninput, onsubmit, onchange;
	uint32_t onpress, onpressend;
	uint32_t onscroll, oncontextmenu;
	uint32_t ondrop;
	uint32_t oncanvas;
	uint32_t userdata;
	double scrollOffset;
	double maxLines;
	double sliderValue;
	double min, max;
	uint32_t resizeEdge;
	uint32_t resizeGrab;
	uint32_t fontId;
	uint32_t flags;
	uint32_t index;
	uint32_t frame;
} wl_element;

// What a node was built from: layout.lua's wl_record, kept beside the nodes for the frame
// comparison and compared by the equivalence test.
typedef struct {
	uint32_t style, over;
	uint32_t flags;
	uint32_t runId;
	uint32_t valueRunId;
	uint32_t font;
	float maxLines;
	float scroll;
	float sliderValue, min, max;
} wl_record;

// A measured line, written by element.pushRun and read by the build: what sizeToRun and a
// growing field need from a Lua font run without touching Lua memory.
typedef struct {
	double width, height;
	uint32_t id, lineCount;
} wl_run_info;

typedef struct {
	float max;
	int32_t width, least, ends;
	uint8_t r, g, b, a;
} wl_bar;

// One slot of the solve's explicit stack, one slot per level of the tree: what the Lua walk
// keeps in its twenty separate arrays, in one struct so the C call has one stack argument.
typedef struct {
	uint32_t index;
	int32_t cursor;
	int32_t visible, autoCount, placed;
	uint8_t phase, mainSet, mainRow, row;
	double parentWidth, parentHeight;
	double main;
	double width, height;
	double contentWidth, contentHeight;
	double containerMain, containerCross;
	double autoMain;
	double totalMain;
	double offset, spacing;
	double aux;
} wl_solver_level;

enum {
	WL_ENTER = 0,
	WL_ASK = 1,
	WL_SOLVE = 2,
	WL_SIZE = 3,
	WL_PLACE = 4,
	WL_NUB = 5,
	WL_NUDGE = 6,
	WL_SCROLL = 7,
	WL_SHIFT = 8,
	WL_DONE = 9
};

// The same size constants as wonderland.style.
enum {
	WL_ABS = 1,
	WL_REL = 2,
	WL_AUTO = 3
};

// The same element flags as wonderland.element.
enum {
	WL_E_HOVERED = 1,
	WL_E_PRESSED = 2,
	WL_E_TEXT_INPUT = 8,
	WL_E_SCROLLS = 16,
	WL_E_SLIDE = 64,
	WL_E_THUMB = 128,
	WL_E_GROWS = 256,
	WL_E_CLIPS = 1024,
	WL_E_BLOCKS = 2048
};

// An element in the arena: the blocks are 512 elements each, the same as
// wonderland.element's BLOCK, SHIFT and MASK. The index is the one a node holds, from
// one.
static wl_element *wl_element_at(wl_element *const *blocks, uint32_t index, uint32_t count)
{
	if (index == 0 || index > count) return NULL;

	return &blocks[(index - 1) >> 9][(index - 1) & 511];
}

static void wl_move_handle(uint32_t *handle, int32_t by)
{
	if (*handle != 0) *handle += (uint32_t)by;
}

// A subtree element.lua's memo kept, put into the arena from slot `base`: the bytes are copied and
// what points at an element, a string, a handler or a carried value is moved by how far the slice it
// points into has moved since it was kept.
EXPORT void wl_native_restore(uint32_t base, uint32_t length, uint32_t frame, int32_t links, int32_t strings,
	int32_t callbacks, int32_t data, wl_element *const *blocks, const wl_element *kept)
{
	for (uint32_t at = 0; at < length; at++) {
		wl_element *item = &blocks[(base + at - 1) >> 9][(base + at - 1) & 511];
		*item = kept[at];
		item->index = base + at;
		item->frame = frame;

		wl_move_handle(&item->childFirst, links);
		wl_move_handle(&item->childLast, links);
		wl_move_handle(&item->nextSibling, links);

		wl_move_handle(&item->text, strings);
		wl_move_handle(&item->name, strings);
		wl_move_handle(&item->inputValue, strings);

		wl_move_handle(&item->onclick, callbacks);
		wl_move_handle(&item->onmousemove, callbacks);
		wl_move_handle(&item->onmousedown, callbacks);
		wl_move_handle(&item->onmouseup, callbacks);
		wl_move_handle(&item->ondblclick, callbacks);
		wl_move_handle(&item->oninput, callbacks);
		wl_move_handle(&item->onsubmit, callbacks);
		wl_move_handle(&item->onchange, callbacks);
		wl_move_handle(&item->onpress, callbacks);
		wl_move_handle(&item->onpressend, callbacks);
		wl_move_handle(&item->onscroll, callbacks);
		wl_move_handle(&item->oncontextmenu, callbacks);
		wl_move_handle(&item->ondrop, callbacks);
		wl_move_handle(&item->oncanvas, callbacks);

		wl_move_handle(&item->userdata, data);
	}
}

// The same PRESENT bits as wonderland.style.PRESENT, which say what a style that stands
// in for another one names.
enum {
	WL_P_WIDTH = 1u << 0,
	WL_P_HEIGHT = 1u << 1,
	WL_P_GAP = 1u << 2,
	WL_P_Z = 1u << 3,
	WL_P_PADDING = 1u << 4,
	WL_P_MARGIN = 1u << 5,
	WL_P_OFFSET = 1u << 6,
	WL_P_BORDER = 1u << 7,
	WL_P_BG = 1u << 8,
	WL_P_FG = 1u << 9,
	WL_P_TEXTURE = 1u << 10,
	WL_P_FONT = 1u << 11,
	WL_P_DIRECTION = 1u << 12,
	WL_P_ALIGN = 1u << 13,
	WL_P_JUSTIFY = 1u << 14,
	WL_P_POSITION = 1u << 15,
	WL_P_VISIBLE = 1u << 16,
	WL_P_BRIGHT = 1u << 17,
	WL_P_BAR = 1u << 18,
	WL_P_RADIUS = 1u << 19,
	WL_P_SHADOW = 1u << 20,
	WL_P_FONT_FAMILY = 1u << 22,
	WL_P_FONT_SIZE = 1u << 23,
	WL_P_FONT_WEIGHT = 1u << 24,
	WL_P_FONT_ITALIC = 1u << 25,
	WL_P_ELLIPSIS = 1u << 26,
	WL_P_BLUR = 1u << 27
};

// Lua's math.min/max, which update only when the second value beats the first, so NaN and
// signed zero come out on the same side as they do in the Lua walk.
static double wl_max(double a, double b) { return a > b ? a : b; }
static double wl_min(double a, double b) { return a < b ? a : b; }

// A position is put on a whole pixel, the same rounding as snap() in layout.lua.
static double wl_snap(double value) { return floor(value + 0.5); }

// Returns 0 when the tree was solved, 1 when a node on the stack is out of the arrays, and
// 2 when a child index is.
EXPORT int wl_native_solve(uint32_t root, uint32_t elementCount, uint32_t capacity, wl_node *nodes, const uint32_t *childIndices,
	wl_bar *bars, wl_element *const *blocks, wl_solver_level *levels, double width, double height)
{
	int32_t top = 0;

	if (root == 0 || root > capacity) return 1;

	levels[0].index = root;
	levels[0].phase = WL_ENTER;
	levels[0].parentWidth = width;
	levels[0].parentHeight = height;
	levels[0].mainSet = 0;
	levels[0].mainRow = 0;

	while (top >= 0) {
		wl_solver_level *s = &levels[top];
		uint8_t phase = s->phase;
		uint32_t index = s->index;

		if (index == 0 || index > capacity) return 1;

		wl_node *node = &nodes[index - 1];

		if (phase == WL_ENTER) {
			if (node->visible == 0) {
				node->x = 0;
				node->y = 0;
				node->width = 0;
				node->height = 0;
				top = top - 1;
			} else {
				int isRow = node->direction == 0;

				if (s->mainSet != 0) {
					double mainOverride = s->main;

					if (s->mainRow != 0) {
						node->widthUnit = WL_ABS;
						node->wantWidth = mainOverride;
					} else {
						node->heightUnit = WL_ABS;
						node->wantHeight = mainOverride;
					}
				}

				double availableWidth = s->parentWidth - node->marginLeft - node->marginRight;
				double availableHeight = s->parentHeight - node->marginTop - node->marginBottom;

				double frameWidth = node->widthUnit == WL_AUTO ? availableWidth
					: (node->widthUnit == WL_REL ? node->wantWidth * availableWidth : node->wantWidth);

				double frameHeight = node->heightUnit == WL_AUTO ? availableHeight
					: (node->heightUnit == WL_REL ? node->wantHeight * availableHeight : node->wantHeight);

				double borderWidth = (double)node->borderLeft + node->borderRight;
				double borderHeight = (double)node->borderTop + node->borderBottom;
				double contentWidth = frameWidth - node->paddingLeft - node->paddingRight - borderWidth;
				double contentHeight = frameHeight - node->paddingTop - node->paddingBottom - borderHeight;

				s->width = frameWidth;
				s->height = frameHeight;
				s->contentWidth = contentWidth;
				s->contentHeight = contentHeight;
				s->containerMain = isRow ? contentWidth : contentHeight;
				s->containerCross = isRow ? contentHeight : contentWidth;
				s->row = isRow ? 1 : 0;
				s->cursor = 0;
				s->totalMain = 0;
				s->visible = 0;
				s->autoCount = 0;
				s->phase = WL_ASK;
			}
		} else if (phase == WL_ASK) {
			int32_t cursor = s->cursor;
			uint32_t count = node->childCount;
			int isRow = s->row != 0;

			if ((uint32_t)cursor < count) {
				int64_t pos = (int64_t)node->firstChild + cursor - 1;
				if (pos < 0 || (uint64_t)pos >= capacity) return 2;
				uint32_t childIndex = childIndices[pos];
				if (childIndex == 0 || childIndex > capacity) return 2;

				wl_node *child = &nodes[childIndex - 1];

				if (child->position != 1) {
					uint8_t childUnit = isRow ? child->widthUnit : child->heightUnit;

					if (childUnit == WL_AUTO) {
						s->autoCount = s->autoCount + 1;
					} else {
						double childWant = isRow ? child->wantWidth : child->wantHeight;
						s->totalMain = s->totalMain
							+ (childUnit == WL_REL ? childWant * s->containerMain : childWant);
						s->visible = s->visible + 1;
					}
				}

				s->cursor = cursor + 1;
			} else {
				double totalGaps = wl_max(0.0, (double)count - 1.0) * node->gap;
				double remaining = s->containerMain - s->totalMain - totalGaps;
				int32_t autoCount = s->autoCount;

				// What is left for the children that asked for what is left is never less
				// than nothing, as in the Lua walk.
				s->autoMain = autoCount > 0 ? wl_max(0.0, remaining / autoCount) : 0.0;
				s->cursor = 0;
				s->phase = WL_SOLVE;
			}
		} else if (phase == WL_SOLVE) {
			int32_t cursor = s->cursor;
			uint32_t count = node->childCount;
			int isRow = s->row != 0;

			if ((uint32_t)cursor < count) {
				int64_t pos = (int64_t)node->firstChild + cursor - 1;
				if (pos < 0 || (uint64_t)pos >= capacity) return 2;
				uint32_t childIndex = childIndices[pos];
				if (childIndex == 0 || childIndex > capacity) return 2;

				wl_node *child = &nodes[childIndex - 1];
				uint8_t childUnit = isRow ? child->widthUnit : child->heightUnit;
				int32_t next = top + 1;

				if (next >= (int32_t)capacity) return 1;

				levels[next].index = childIndex;
				levels[next].phase = WL_ENTER;
				levels[next].parentWidth = s->contentWidth;
				levels[next].parentHeight = s->contentHeight;
				levels[next].mainRow = isRow ? 1 : 0;

				if (childUnit == WL_AUTO) {
					levels[next].main = s->autoMain;
					levels[next].mainSet = 1;
				} else {
					levels[next].mainSet = 0;
				}

				s->cursor = cursor + 1;
				top = next;
			} else {
				s->totalMain = 0;
				s->visible = 0;
				s->cursor = 0;
				s->phase = WL_SIZE;
			}
		} else if (phase == WL_SIZE) {
			int32_t cursor = s->cursor;
			uint32_t count = node->childCount;
			int isRow = s->row != 0;

			if ((uint32_t)cursor < count) {
				int64_t pos = (int64_t)node->firstChild + cursor - 1;
				if (pos < 0 || (uint64_t)pos >= capacity) return 2;
				uint32_t childIndex = childIndices[pos];
				if (childIndex == 0 || childIndex > capacity) return 2;

				wl_node *child = &nodes[childIndex - 1];

				if ((child->width > 0 || child->height > 0) && child->position != 1) {
					double childMainMargin = isRow
						? (double)child->marginLeft + child->marginRight
						: (double)child->marginTop + child->marginBottom;
					double childSize = isRow ? child->width : child->height;

					s->totalMain = (s->totalMain + childSize) + childMainMargin;
					s->visible = s->visible + 1;
				}

				s->cursor = cursor + 1;
			} else {
				int32_t visibleChildren = s->visible;
				double totalGaps = wl_max(0.0, (double)visibleChildren - 1.0) * node->gap;
				double freeSpace = s->containerMain - (s->totalMain + totalGaps);
				double offset = 0;
				double spacing = node->gap;

				if (node->justify == 1) {
					offset = freeSpace / 2;
				} else if (node->justify == 2) {
					offset = freeSpace;
				} else if (node->justify == 3 && count > 1) {
					spacing = spacing + freeSpace / ((double)count - 1.0);
				} else if (node->justify == 4 && count > 0) {
					double unit = freeSpace / count;
					offset = unit / 2;
					spacing = spacing + unit;
				}

				s->offset = offset;
				s->spacing = spacing;
				s->placed = 0;
				s->cursor = 0;
				s->phase = WL_PLACE;
			}
		} else if (phase == WL_PLACE) {
			int32_t cursor = s->cursor;
			uint32_t count = node->childCount;
			int isRow = s->row != 0;

			if ((uint32_t)cursor < count) {
				int64_t pos = (int64_t)node->firstChild + cursor - 1;
				if (pos < 0 || (uint64_t)pos >= capacity) return 2;
				uint32_t childIndex = childIndices[pos];
				if (childIndex == 0 || childIndex > capacity) return 2;

				wl_node *child = &nodes[childIndex - 1];
				int shown = child->width > 0 || child->height > 0;

				if (shown && child->position == 1) {
					if (isRow) {
						child->x = wl_snap(node->paddingLeft + node->borderLeft + child->x);
						child->y = wl_snap(node->paddingTop + node->borderTop + child->y);
					} else {
						child->y = wl_snap(node->paddingTop + node->borderTop + child->y);
						child->x = wl_snap(node->paddingLeft + node->borderLeft + child->x);
					}
				} else if (shown) {
					int32_t placed = s->placed + 1;
					s->placed = placed;
					int last = placed == s->visible;

					double offset = s->offset;
					double mainPos = offset + (isRow ? node->paddingLeft + node->borderLeft : node->paddingTop + node->borderTop);
					double childMain = (isRow ? child->x : child->y) + mainPos;

					if (isRow) {
						child->x = wl_snap(childMain);
					} else {
						child->y = wl_snap(childMain);
					}

					double childSize = isRow ? child->width : child->height;
					offset = (offset + childSize) + (last ? 0.0 : s->spacing);
					s->offset = offset;

					double crossOffset = (isRow ? node->paddingTop + node->borderTop : node->paddingLeft + node->borderLeft)
						+ (isRow ? child->y : child->x);
					double childCrossMargin = isRow
						? (double)child->marginTop + child->marginBottom
						: (double)child->marginLeft + child->marginRight;
					double childCrossSize = isRow ? child->height : child->width;
					double cross = crossOffset;

					if (node->align == 1) {
						cross = crossOffset + (s->containerCross - childCrossSize - childCrossMargin) / 2;
					} else if (node->align == 2) {
						cross = crossOffset + s->containerCross - childCrossSize - childCrossMargin;
					}

					if (isRow) {
						child->y = wl_snap(cross);
					} else {
						child->x = wl_snap(cross);
					}
				}

				s->cursor = cursor + 1;
			} else {
				s->cursor = 0;
				s->phase = WL_NUB;
			}
		} else if (phase == WL_NUB) {
			const wl_element *slider = wl_element_at(blocks, node->element, elementCount);

			if (slider != NULL && (slider->flags & WL_E_SLIDE) != 0 && node->childCount > 0) {
				double range = slider->max - slider->min;
				double at1 = range != 0 ? (slider->sliderValue - slider->min) / range : 0;

				s->aux = at1 < 0 ? 0 : (at1 > 1 ? 1 : at1);
				s->cursor = 0;
				s->phase = WL_NUDGE;
			} else {
				s->phase = WL_SCROLL;
			}
		} else if (phase == WL_NUDGE) {
			int32_t cursor = s->cursor;
			uint32_t count = node->childCount;
			int isRow = s->row != 0;

			if ((uint32_t)cursor < count) {
				int64_t pos = (int64_t)node->firstChild + cursor - 1;
				if (pos < 0 || (uint64_t)pos >= capacity) return 2;
				uint32_t childIndex = childIndices[pos];
				if (childIndex == 0 || childIndex > capacity) return 2;

				wl_node *child = &nodes[childIndex - 1];

				if (child->thumb != 0) {
					double size = isRow ? child->width : child->height;
					double travel = s->containerMain - size;

					if (travel < 0) {
						travel = 0;
					}

					if (isRow) {
						child->x = wl_snap(node->paddingLeft + node->borderLeft + s->aux * travel);
					} else {
						child->y = wl_snap(node->paddingTop + node->borderTop + s->aux * travel);
					}
				}

				s->cursor = cursor + 1;
			} else {
				s->phase = WL_SCROLL;
			}
		} else if (phase == WL_SCROLL) {
			if (node->scrolls == 1) {
				double most = wl_max(0.0, s->offset - s->containerMain);
				double scroll = wl_min(wl_max(node->scroll, 0.0), most);

				node->scroll = scroll;
				bars[index - 1].max = (float)most;

				if (scroll > 0) {
					s->aux = scroll;
					s->cursor = 0;
					s->phase = WL_SHIFT;
				} else {
					s->phase = WL_DONE;
				}
			} else {
				s->phase = WL_DONE;
			}
		} else if (phase == WL_SHIFT) {
			int32_t cursor = s->cursor;
			uint32_t count = node->childCount;
			int isRow = s->row != 0;

			if ((uint32_t)cursor < count) {
				int64_t pos = (int64_t)node->firstChild + cursor - 1;
				if (pos < 0 || (uint64_t)pos >= capacity) return 2;
				uint32_t childIndex = childIndices[pos];
				if (childIndex == 0 || childIndex > capacity) return 2;

				wl_node *child = &nodes[childIndex - 1];

				if (isRow) {
					child->x = child->x - s->aux;
				} else {
					child->y = child->y - s->aux;
				}

				s->cursor = cursor + 1;
			} else {
				s->phase = WL_DONE;
			}
		} else {
			double x = node->marginLeft;
			double y = node->marginTop;

			if (node->position == 1) {
				if (node->left != 0) {
					x = x + node->left;
				} else if (node->right != 0) {
					x = x - node->right;
				}

				if (node->top != 0) {
					y = y + node->top;
				} else if (node->bottom != 0) {
					y = y - node->bottom;
				}
			}

			node->width = s->width;
			node->height = s->height;
			node->x = wl_snap(x);
			node->y = wl_snap(y);
			top = top - 1;
		}
	}

	return 0;
}

// applyOver in layout.lua: what the style the pointer picked names is written over what
// the base style said. A field the style does not name is left alone.
static void wl_apply_over(const wl_style *given, wl_node *node)
{
	uint32_t present = given->flags;

	if (present & WL_P_WIDTH) {
		node->widthUnit = given->widthUnit;
		node->wantWidth = given->wantWidth;
	}

	if (present & WL_P_HEIGHT) {
		node->heightUnit = given->heightUnit;
		node->wantHeight = given->wantHeight;
	}

	if (present & WL_P_GAP) {
		node->gap = given->gap;
	}

	if (present & WL_P_Z) {
		node->zIndex = given->zIndex;
	}

	if (present & WL_P_DIRECTION) {
		node->direction = given->direction;
	}

	if (present & WL_P_ALIGN) {
		node->align = given->align;
	}

	if (present & WL_P_JUSTIFY) {
		node->justify = given->justify;
	}

	if (present & WL_P_POSITION) {
		node->position = given->position;
	}

	if (present & WL_P_VISIBLE) {
		node->visible = given->visible;
	}

	if (present & WL_P_PADDING) {
		node->paddingTop = given->paddingTop;
		node->paddingRight = given->paddingRight;
		node->paddingBottom = given->paddingBottom;
		node->paddingLeft = given->paddingLeft;
	}

	if (present & WL_P_MARGIN) {
		node->marginTop = given->marginTop;
		node->marginRight = given->marginRight;
		node->marginBottom = given->marginBottom;
		node->marginLeft = given->marginLeft;
	}

	if (present & WL_P_OFFSET) {
		node->top = given->top;
		node->left = given->left;
		node->right = given->right;
		node->bottom = given->bottom;
	}

	if (present & WL_P_BORDER) {
		node->borderTop = given->borderTop;
		node->borderRight = given->borderRight;
		node->borderBottom = given->borderBottom;
		node->borderLeft = given->borderLeft;
		node->borderR = given->borderR;
		node->borderG = given->borderG;
		node->borderB = given->borderB;
		node->borderA = given->borderA;
	}

	if (present & WL_P_BG) {
		node->bgR = given->bgR;
		node->bgG = given->bgG;
		node->bgB = given->bgB;
		node->bgA = given->bgA;
		node->paint = 1;
	}

	if (present & WL_P_FG) {
		node->fgR = given->fgR;
		node->fgG = given->fgG;
		node->fgB = given->fgB;
		node->fgA = given->fgA;
	}

	if (present & WL_P_TEXTURE) {
		node->texture = given->texture;
		node->u0 = given->u0;
		node->v0 = given->v0;
		node->u1 = given->u1;
		node->v1 = given->v1;
		node->paint = 1;
	}

	if (present & WL_P_BRIGHT) {
		node->bright = given->bright;
	}

	if (present & WL_P_RADIUS) {
		node->radius = given->radius;
	}

	if (present & WL_P_BLUR) {
		node->blur = given->blur;
	}

	if (present & WL_P_SHADOW) {
		node->shadowX = given->shadowX;
		node->shadowY = given->shadowY;
		node->shadowBlur = given->shadowBlur;
		node->shadowR = given->shadowR;
		node->shadowG = given->shadowG;
		node->shadowB = given->shadowB;
		node->shadowA = given->shadowA;
	}
}

// One colour channel lightened by a node's brightness, the same floor and clamp as
// `math.min(255, math.floor(colour * bright + 0.5))` in layout.lua.
static uint8_t wl_lit(uint8_t value, double bright)
{
	double lit = floor((double)value * bright + 0.5);

	if (lit > 255.0) {
		lit = 255.0;
	}

	return (uint8_t)(int32_t)lit;
}

// lighten in layout.lua: every opaque colour a node holds is multiplied by node.bright.
static void wl_lighten(wl_node *node)
{
	double bright = node->bright;

	node->bgR = wl_lit(node->bgR, bright);
	node->bgG = wl_lit(node->bgG, bright);
	node->bgB = wl_lit(node->bgB, bright);
	node->borderR = wl_lit(node->borderR, bright);
	node->borderG = wl_lit(node->borderG, bright);
	node->borderB = wl_lit(node->borderB, bright);

	node->fgR = wl_lit(node->fgR, bright);
	node->fgG = wl_lit(node->fgG, bright);
	node->fgB = wl_lit(node->fgB, bright);
	node->shadowR = wl_lit(node->shadowR, bright);
	node->shadowG = wl_lit(node->shadowG, bright);
	node->shadowB = wl_lit(node->shadowB, bright);
}

// Screen:add in layout.lua: one node and its record, filled from the element and the style
// it picks. Returns 0, or 1 when the screen was not reserved for this many nodes.
static int wl_build_add(wl_node *nodes, wl_record *records, wl_bar *bars,
	const wl_style *styles, const wl_element *element, double brightIn, double blurIn,
	uint32_t *count, uint32_t capacity)
{
	if (*count >= capacity) return 1;

	*count = *count + 1;
	uint32_t index = *count;
	wl_node *node = &nodes[index - 1];
	uint32_t flags = element->flags;
	uint32_t over = 0;

	if ((flags & WL_E_PRESSED) != 0 && element->activeStyle != 0) {
		over = element->activeStyle;
	} else if ((flags & WL_E_HOVERED) != 0 && element->hoverStyle != 0) {
		over = element->hoverStyle;
	}

	const wl_style *given = &styles[element->baseStyle];

	// Each style prefix in one copy: the fields of a style are the first fields of a node,
	// field for field and type for type.
	memcpy(node, given, offsetof(wl_style, barWidth));

	node->element = element->index;
	node->thumb = (flags & WL_E_THUMB) != 0 ? 1 : 0;
	node->style = over != 0 ? over : element->baseStyle;
	node->x = 0;
	node->y = 0;
	node->width = 0;
	node->height = 0;
	node->firstChild = 0;
	node->childCount = 0;
	node->run = 0;
	node->runId = 0;

	wl_record *record = &records[index - 1];
	record->style = element->baseStyle;
	record->over = over;
	record->flags = flags;
	record->font = element->fontId;
	record->maxLines = (float)element->maxLines;
	record->sliderValue = (float)element->sliderValue;
	record->min = (float)element->min;
	record->max = (float)element->max;
	record->runId = 0;
	record->valueRunId = 0;

	node->scrolls = (flags & WL_E_SCROLLS) != 0 ? 1
		: ((flags & WL_E_CLIPS) != 0 ? 2 : 0);
	node->scroll = wl_snap(element->scrollOffset);
	record->scroll = (float)node->scroll;

	if (node->scrolls == 1) {
		wl_bar *bar = &bars[index - 1];
		bar->max = 0;
		bar->width = given->barWidth;
		bar->least = given->barLeast;
		bar->ends = given->barEnds;
		bar->r = given->barR;
		bar->g = given->barG;
		bar->b = given->barB;
		bar->a = given->barA;

		if (bar->width > 0) {
			node->paddingRight = node->paddingRight + bar->width;
		}
	}

	const wl_style *worn = over != 0 ? &styles[over] : NULL;

	if (worn != NULL) {
		node->styleFlags = node->styleFlags | (worn->flags & 0xffffu);
		wl_apply_over(worn, node);
	}

	// A blur is taken whole from the nearest style that named one, and handed down until
	// another says otherwise; a brightness is a product handed down as the node keeps it.
	int hasSpread = 0;
	double spread = 0;
	if (worn != NULL && (worn->flags & WL_P_BLUR) != 0) {
		hasSpread = 1;
		spread = (double)worn->blur;
	} else if ((given->flags & WL_P_BLUR) != 0) {
		hasSpread = 1;
		spread = (double)given->blur;
	}

	node->blur = (float)(hasSpread != 0 ? spread : blurIn);

	double bright = (double)node->bright * brightIn;
	node->bright = (float)bright;

	if (bright != 1.0) {
		wl_lighten(node);
	}

	return 0;
}

// Screen:build, sizeToRun and pushChildren in layout.lua: the nodes of one element tree in
// depth first order, the runs of child indices that go with them and the screen's runs
// mapping's inputs. Returns 0, 1 when an index is out of its array, or 2 when the tree holds more
// elements than the frame made, which is a tree that holds itself.
EXPORT int wl_native_build(uint32_t runCount, uint32_t rootElement, uint32_t elementCount,
	uint32_t capacity, wl_node *nodes, uint32_t *childIndices, wl_bar *bars, wl_record *records,
	const wl_style *styles, wl_element *const *blocks, const wl_run_info *runInfo,
	uint32_t *buildElement, uint32_t *buildParent, uint32_t *buildSlot, uint32_t *out,
	uint32_t *runNodes, uint32_t *runHandles)
{
	uint32_t top = 1;
	uint32_t count = 0;
	uint32_t childCount = 0;
	uint32_t root = 0;
	uint32_t runNodeCount = 0;

	if (capacity == 0 || rootElement == 0 || rootElement > elementCount) return 1;

	buildElement[0] = rootElement;
	buildParent[0] = 0;
	buildSlot[0] = 0;

	while (top > 0) {
		uint32_t elementIndex = buildElement[top - 1];
		uint32_t parentNode = buildParent[top - 1];
		uint32_t slot = buildSlot[top - 1];
		top = top - 1;

		if (elementIndex == 0 || elementIndex > elementCount) return 1;
		if (count >= elementCount) return 2;
		const wl_element *entry =
			&blocks[(elementIndex - 1) >> 9][(elementIndex - 1) & 511];

		double fgR = 0, fgG = 0, fgB = 0, fgA = 0;
		uint32_t font = 0;
		double bright = 1.0;
		double blur = 0.0;

		if (parentNode != 0) {
			if (parentNode > count) return 1;
			const wl_node *parent = &nodes[parentNode - 1];
			fgR = parent->fgR;
			fgG = parent->fgG;
			fgB = parent->fgB;
			fgA = parent->fgA;
			font = parent->font;
			bright = (double)parent->bright;
			blur = (double)parent->blur;
		}

		int status = wl_build_add(nodes, records, bars, styles, entry, bright, blur,
			&count, capacity);
		if (status != 0) return status;

		uint32_t nodeIndex = count;
		if (slot != 0) {
			if (slot > capacity) return 1;
			childIndices[slot - 1] = nodeIndex;
		} else {
			root = nodeIndex;
		}

		wl_node *made = &nodes[nodeIndex - 1];

		if (made->fgA == 0) {
			made->fgR = (uint8_t)fgR;
			made->fgG = (uint8_t)fgG;
			made->fgB = (uint8_t)fgB;
			made->fgA = (uint8_t)fgA;
		}

		const wl_style *base = &styles[entry->baseStyle];
		uint32_t named = base->font != 0 ? base->font : entry->fontId;
		made->font = (named != 0 ? named : font) + 1;

		uint32_t measuredHandle = entry->run;
		if (measuredHandle != 0 && measuredHandle <= runCount) {
			const wl_run_info *run = &runInfo[measuredHandle - 1];

			if (runNodeCount >= capacity) return 1;
			runNodes[runNodeCount] = nodeIndex;
			runHandles[runNodeCount] = measuredHandle;
			runNodeCount = runNodeCount + 1;

			made->run = nodeIndex;
			made->runId = run->id;

			wl_record *record = &records[nodeIndex - 1];
			record->runId = run->id;

			if ((made->styleFlags & WL_P_WIDTH) == 0) {
				made->widthUnit = WL_ABS;
				made->wantWidth = run->width;
			}

			if ((made->styleFlags & WL_P_HEIGHT) == 0) {
				made->heightUnit = WL_ABS;
				made->wantHeight = run->height;
			}
		}

		uint32_t valueHandle = entry->valueRun;
		if (valueHandle != 0 && valueHandle <= runCount) {
			const wl_run_info *valueRun = &runInfo[valueHandle - 1];
			wl_record *record = &records[nodeIndex - 1];
			record->valueRunId = valueRun->id;

			if ((entry->flags & WL_E_GROWS) != 0) {
				double lines = (double)valueRun->lineCount;
				double most = entry->maxLines;

				if (most > 0 && lines > most) {
					lines = most;
				}

				double height = valueRun->height * lines / (double)valueRun->lineCount
					+ (double)made->paddingTop + (double)made->paddingBottom
					+ (double)made->borderTop + (double)made->borderBottom;
				made->heightUnit = WL_ABS;
				made->wantHeight = height;
			}
		}

		uint32_t firstChild = childCount + 1;
		uint32_t children = entry->childCount;
		childCount = childCount + children;
		made->firstChild = firstChild;
		made->childCount = children;

		if (children > 0) {
			uint32_t child = entry->childFirst;

			for (uint32_t at = 1; at <= children; at++) {
				uint32_t next = top + children - at + 1;

				if (child == 0 || child > elementCount) return 1;
				if (next > capacity) return 2;

				buildElement[next - 1] = child;
				buildParent[next - 1] = nodeIndex;
				buildSlot[next - 1] = firstChild + at - 1;
				child = (&blocks[(child - 1) >> 9][(child - 1) & 511])->nextSibling;
			}

			top = top + children;
		}
	}

	out[0] = count;
	out[1] = childCount;
	out[2] = root;
	out[3] = runNodeCount;

	return 0;
}

// markNode in layout.lua: what the pointer is over, from the boxes a solve produced.
// The stack arrays are the screen's own; out receives marked, hover count, hover key and
// hover tag. Returns 0, or 1 when a node is out of the arrays, or 2 when an element is
// missing.
EXPORT int wl_native_mark(uint32_t elementCount, uint32_t index, int32_t pressed,
	uint32_t capacity, wl_node *nodes, const uint32_t *childIndices, wl_element *const *blocks,
	uint32_t *markIndex, double *markX, double *markY, int32_t *markZ, uint32_t *hitElement,
	int32_t *hitZ, uint32_t *hitOrder, uint8_t *hitStyles, uint32_t *pointerHovered,
	double *out, double x, double y, double parentX, double parentY)
{
	if (capacity < 2 || index == 0 || index > capacity) return 1;

	uint32_t top = 1;
	markIndex[1] = index;
	markX[1] = parentX;
	markY[1] = parentY;
	markZ[1] = 0;

	uint32_t hits = 0;
	uint32_t order = 0;
	int32_t blockZ = 0;
	uint32_t blockOrder = 0;

	while (top > 0) {
		uint32_t nodeIndex = markIndex[top];
		double givenX = markX[top];
		double givenY = markY[top];
		int32_t givenZ = markZ[top];
		top = top - 1;

		if (nodeIndex == 0 || nodeIndex > capacity) return 1;

		const wl_node *node = &nodes[nodeIndex - 1];
		double absX = givenX + node->x;
		double absY = givenY + node->y;
		int32_t z = node->zIndex > givenZ ? node->zIndex : givenZ;
		order = order + 1;

		int inside = x >= absX && x <= absX + node->width
			&& y >= absY && y <= absY + node->height;

		if (node->scrolls == 0 || inside) {
			uint32_t count = node->childCount;

			if (count > 0) {
				uint32_t first = node->firstChild;

				for (uint32_t at = count; at-- > 0;) {
					top = top + 1;
					if (top >= capacity) return 1;

					markIndex[top] = childIndices[first + at - 1];
					markX[top] = absX;
					markY[top] = absY;
					markZ[top] = z;
				}
			}

			if (node->visible != 0 && inside) {
				wl_element *element = wl_element_at(blocks, node->element, elementCount);
				if (element == NULL) return 2;

				if ((element->flags & WL_E_BLOCKS) != 0
					&& (blockOrder == 0 || z > blockZ
						|| (z == blockZ && order > blockOrder))) {
					blockZ = z;
					blockOrder = order;
				}

				hits = hits + 1;
				if (hits >= capacity) return 1;

				hitElement[hits] = node->element;
				hitZ[hits] = z;
				hitOrder[hits] = order;
				hitStyles[hits] = (uint8_t)((element->hoverStyle != 0 ? 1 : 0)
					| (pressed && element->activeStyle != 0 ? 2 : 0));
			}
		}
	}

	int marked = 0;
	uint32_t hoverCount = 0;
	uint32_t hoverTag = 0;
	double hoverSum = 0;

	for (uint32_t at = 1; at <= hits; at++) {
		int32_t z = hitZ[at];
		uint32_t atOrder = hitOrder[at];

		if (blockOrder == 0 || !(z < blockZ
			|| (z == blockZ && atOrder < blockOrder))) {
			uint32_t handle = hitElement[at];
			wl_element *element = wl_element_at(blocks, handle, elementCount);
			if (element == NULL) return 2;

			if ((hitStyles[at] & 3) != 0) marked = 1;

			element->flags = element->flags | WL_E_HOVERED;
			if (pressed != 0) {
				element->flags = element->flags | WL_E_PRESSED;
			}

			hoverCount = hoverCount + 1;
			if (hoverCount >= capacity) return 1;

			hoverSum = hoverSum + (double)handle;
			hoverTag = hoverTag ^ handle;
			pointerHovered[hoverCount] = handle;
		}
	}

	out[0] = (double)marked;
	out[1] = (double)hoverCount;
	out[2] = (double)hoverCount * 4294967296.0 + hoverSum;
	out[3] = (double)(int32_t)hoverTag;

	return 0;
}

// collectHover in plugin/layout.lua: the boxes a point is in, in the order the painter
// reaches them, and the topmost box that takes the pointer. out receives the hit count,
// blockZ and blockOrder. Returns 0, or 1 when a node is out of the arrays, or 2 when an
// element is missing.
EXPORT int wl_native_hover(uint32_t elementCount, uint32_t root, uint32_t capacity,
	const wl_node *nodes, const uint32_t *childIndices, wl_element *const *blocks,
	uint32_t *stackIndex, double *stackX, double *stackY, int32_t *stackZ, uint32_t *hitIndex,
	double *hitX, double *hitY, int32_t *hitZ, uint32_t *hitOrder, double *out, double x,
	double y)
{
	if (capacity < 2 || root == 0 || root > capacity) return 1;

	uint32_t top = 1;
	stackIndex[1] = root;
	stackX[1] = 0;
	stackY[1] = 0;
	stackZ[1] = 0;

	uint32_t hits = 0;
	uint32_t order = 0;
	int32_t blockZ = 0;
	uint32_t blockOrder = 0;

	while (top > 0) {
		uint32_t nodeIndex = stackIndex[top];
		double givenX = stackX[top];
		double givenY = stackY[top];
		int32_t givenZ = stackZ[top];
		top = top - 1;

		if (nodeIndex == 0 || nodeIndex > capacity) return 1;

		const wl_node *node = &nodes[nodeIndex - 1];
		double absX = givenX + node->x;
		double absY = givenY + node->y;
		int32_t z = node->zIndex > givenZ ? node->zIndex : givenZ;
		order = order + 1;

		int inside = x >= absX && x <= absX + node->width
			&& y >= absY && y <= absY + node->height;

		if (node->scrolls == 0 || inside) {
			uint32_t count = node->childCount;

			if (count > 0) {
				uint32_t first = node->firstChild;

				for (uint32_t at = count; at-- > 0;) {
					top = top + 1;
					if (top >= capacity) return 1;

					stackIndex[top] = childIndices[first + at - 1];
					stackX[top] = absX;
					stackY[top] = absY;
					stackZ[top] = z;
				}
			}

			if (inside) {
				hits = hits + 1;
				if (hits >= capacity) return 1;

				hitIndex[hits] = nodeIndex;
				hitX[hits] = absX;
				hitY[hits] = absY;
				hitZ[hits] = z;
				hitOrder[hits] = order;

				if (node->visible != 0) {
					wl_element *element = wl_element_at(blocks, node->element, elementCount);
					if (element == NULL) return 2;

					if ((element->flags & WL_E_BLOCKS) != 0
						&& (blockOrder == 0 || z > blockZ
							|| (z == blockZ && order > blockOrder))) {
						blockZ = z;
						blockOrder = order;
					}
				}
			}
		}
	}

	out[0] = (double)hits;
	out[1] = (double)blockZ;
	out[2] = (double)blockOrder;

	return 0;
}

// collectTextLua in plugin/text.lua: the elements a measure has something to do for -- the ones that
// draw a line, hold one to be sized by, or name a font -- in the order the tree is walked, each with
// the entry above it that its font is inherited from, nought for none. Returns how many there are,
// or -1 for a tree that holds itself. The stack and the entries hold one slot an element.
EXPORT int wl_native_texts(uint32_t root, uint32_t elementCount, const wl_style *styles,
	wl_element *const *blocks, uint32_t *stackElement, uint32_t *stackFrom, uint32_t *entryElement,
	uint32_t *entryFrom)
{
	const uint32_t typography = WL_P_FONT_FAMILY | WL_P_FONT_SIZE | WL_P_FONT_WEIGHT | WL_P_FONT_ITALIC;
	uint32_t top = 1, entries = 0, seen = 0;

	stackElement[0] = root;
	stackFrom[0] = 0;

	while (top > 0) {
		uint32_t index = stackElement[--top];
		uint32_t from = stackFrom[top];
		const wl_element *element = wl_element_at(blocks, index, elementCount);

		if (element == NULL || ++seen > elementCount) return -1;

		if (element->nextSibling != 0 && index != root) {
			stackElement[top] = element->nextSibling;
			stackFrom[top++] = from;
		}

		const wl_style *base = &styles[element->baseStyle];
		uint32_t sized = WL_E_TEXT_INPUT | WL_E_GROWS;

		if (element->text != 0 || base->font != 0 || (base->flags & typography) != 0
			|| (element->flags & sized) == sized) {
			entryElement[entries] = index;
			entryFrom[entries] = from;
			from = ++entries;
		}

		if (element->childFirst != 0) {
			stackElement[top] = element->childFirst;
			stackFrom[top++] = from;
		}
	}

	return (int)entries;
}

// collectCutsLua in plugin/layout.lua: the lines that asked to be cut to the room they have, each
// with how much that is. Returns how many there are, or -1 when a node is out of the arrays. The
// stack and the cuts hold one slot a node.
EXPORT int wl_native_cuts(uint32_t root, uint32_t elementCount, uint32_t nodeCount,
	const wl_node *nodes, const uint32_t *childIndices, wl_element *const *blocks,
	uint32_t *stackIndex, double *stackX, double *stackRight, uint32_t *cutNode, double *cutWidth,
	double right)
{
	uint32_t top = 1, cuts = 0;

	stackIndex[0] = root;
	stackX[0] = 0;
	stackRight[0] = right;

	while (top > 0) {
		uint32_t index = stackIndex[--top];
		double room = stackRight[top];

		if (index == 0 || index > nodeCount) return -1;

		const wl_node *node = &nodes[index - 1];
		double x = stackX[top] + node->x;

		if (node->run != 0 && (node->styleFlags & WL_P_ELLIPSIS) != 0) {
			const wl_element *element = wl_element_at(blocks, node->element, elementCount);
			double width = wl_min(node->width, room - x) - node->paddingLeft - node->paddingRight
				- node->borderLeft - node->borderRight;

			if (element == NULL) return -1;

			if (element->fontId != 0 && element->text != 0 && width > 0) {
				cutNode[cuts] = index;
				cutWidth[cuts++] = width;
			}
		}

		double contentRight = x + node->width - node->paddingRight;
		double limit = contentRight;

		for (uint32_t at = node->childCount; at-- > 0;) {
			uint32_t child = childIndices[node->firstChild + at - 1];

			stackIndex[top] = child;
			stackX[top] = x;
			stackRight[top++] = wl_min(room, limit);

			// What is laid over a row is not the next thing in it.
			if (node->direction == 0) {
				if (child == 0 || child > nodeCount) return -1;
				if (nodes[child - 1].position != 1) limit = wl_min(contentRight, x + nodes[child - 1].x);
			}
		}
	}

	return (int)cuts;
}

// ────────────────────────────────────────────────────────────────
// the draw walk
// ────────────────────────────────────────────────────────────────

// One placed glyph and one line of a run: font.lua's wl_glyph and wl_line.
typedef struct {
	float x;
	int32_t y, width, height;
	uint32_t uv0, uv1;
	float pen;
	float advance;
	uint32_t texture;
	uint32_t cluster;
	int32_t own;
} wl_glyph;

typedef struct {
	int32_t first, count;
	int32_t rtl;
	double width;
} wl_line;

// What a run is drawn from, kept by the run beside its two arrays: font.lua's wl_run_view.
typedef struct {
	const wl_glyph *glyphs;
	const wl_line *lines;
	double width, height;
	int32_t count, lineCount;
} wl_run_view;

// One quad as the gpu is given it: quad_batch.lua's wl_instance.
typedef struct {
	float c0x, c0y, c1x, c1y, c2x, c2y, c3x, c3y;
	float centreX, centreY;
	float innerX, innerY;
	float texture;
	float z;
	uint32_t rgba;
	uint16_t u0, v0, u1, v1;
	uint16_t radius, band, blur;
	uint8_t own, border;
	float clipLeft, clipTop, clipRight, clipBottom;
} wl_instance;

// The clip a box is drawn in, and the box its round corners belong to where it has any.
typedef struct {
	double left, top, right, bottom;
	double radius;
	double boxLeft, boxTop, boxRight, boxBottom;
} wl_walk_clip;

// One level of the tree the walk is in: the node, which of its children is next, where it is, and
// which level keeps the clip it is drawn in -- one above it, or its own where it scrolls. A level
// is named rather than pointed at so that the stack can be copied to a bigger one.
typedef struct {
	uint32_t node, cursor, phase, clip;
	double x, y, z;
	wl_walk_clip own;
} wl_walk_level;

// What a walk is drawn with, where it has got to, and what it stopped for: plugin/ui.lua's
// wl_walk. Everything the C side keeps between two calls of one frame is here.
typedef struct {
	const wl_node *nodes;
	const uint32_t *childIndices;
	const wl_bar *bars;
	const wl_run_view *const *runViews;
	wl_element *const *blocks;
	wl_instance *instances;
	uint32_t *batchRuns;
	wl_walk_level *levels;
	double width, height;
	double x, y, z;
	wl_walk_clip clip;
	uint32_t nodeCount, elementCount, caretElement;
	uint32_t capacity, quads, runCount, texture;
	uint32_t levelCapacity, top;
	uint32_t node, needed;
} wl_walk;

// What a walk stopped for. Everything but WL_WALK_DONE and WL_WALK_BROKEN is answered by the
// caller, which then calls again.
enum {
	WL_WALK_DONE = 0,
	WL_WALK_QUADS = 1,  // the batch has no room for the next node: `needed` more quads
	WL_WALK_LEVELS = 2, // the tree is deeper than the levels there are
	WL_WALK_CANVAS = 3, // `node` draws itself, at x, y and z and in `clip`
	WL_WALK_FIELD = 4,  // `node` is the field with the caret: its whole subtree is the caller's
	WL_WALK_BROKEN = 5
};

// Where a level is: nothing of it drawn, drawn as far as its canvas, or drawn and going through
// its children.
enum { WL_LEVEL_ENTER = 0, WL_LEVEL_CANVAS = 1, WL_LEVEL_CHILDREN = 2, WL_LEVEL_LEAVE = 3 };

// The most quads a node draws besides its text: a shadow, a background and four borders.
enum { WL_NODE_QUADS = 6, WL_BAR_QUADS = 2 };

#define WL_UV_WHOLE 0xFFFFFFFFu

// A quad on its way to the batch, in pixels: quad_batch.lua's request.
typedef struct {
	double left, top, right, bottom;
	double z;
	double radius, band, blur, border, spread;
	int hasBand;
	uint32_t colour, texture, uv0, uv1;
	uint8_t own;
} wl_quad;

// A whole number that may be negative or past 32 bits, wrapped to 32 as LuaJIT's bit.tobit does.
static uint32_t wl_wrap(double value) { return (uint32_t)(int64_t)value; }

static uint32_t wl_rgba(uint8_t r, uint8_t g, uint8_t b, uint8_t a)
{
	return (uint32_t)r | (uint32_t)g << 8 | (uint32_t)b << 16 | (uint32_t)a << 24;
}

// toHalf in quad_batch.lua.
static uint16_t wl_half(double value)
{
	if (!(value > 0)) return 0;

	float narrow = (float)value;
	uint32_t bits;
	memcpy(&bits, &narrow, sizeof bits);
	uint32_t exponent = (bits >> 23) & 0xff;

	if (exponent < 113) return 0;
	if (exponent > 143) return 0x7bff;

	return (uint16_t)(((exponent - 112) << 10) + (((bits & 0x7fffff) + 0x1000) >> 13));
}

// convertZ in plugin/ui.lua.
static double wl_depth(double z) { return 1 - wl_min(z, 100000) / 1000000; }

// The next instance of the batch, in the run of the picture it samples: openRun in quad_batch.lua.
// A plain colour, picture nought, is drawn in whatever run is open. The caller has checked that
// there is room.
static wl_instance *wl_batch_next(wl_walk *walk, uint32_t texture)
{
	if (texture != 0 && texture != walk->texture) {
		if (walk->texture != 0) walk->batchRuns[walk->runCount++ * 2 + 1] = walk->quads;

		walk->batchRuns[(walk->runCount - 1) * 2] = texture;
		walk->texture = texture;
	}

	return &walk->instances[walk->quads++];
}

// putCorners in quad_batch.lua. What is left out of the instance here is written by the caller.
static void wl_put_corners(wl_instance *to, const wl_quad *q, double left, double top, double right,
	double bottom)
{
	to->c0x = (float)left;
	to->c0y = (float)top;
	to->c1x = (float)right;
	to->c1y = (float)top;
	to->c2x = (float)right;
	to->c2y = (float)bottom;
	to->c3x = (float)left;
	to->c3y = (float)bottom;
	to->u0 = (uint16_t)(q->uv0 & 0xffff);
	to->v0 = (uint16_t)(q->uv0 >> 16);
	to->u1 = (uint16_t)(q->uv1 & 0xffff);
	to->v1 = (uint16_t)(q->uv1 >> 16);
	to->z = (float)q->z;
	to->rgba = q->colour;
	to->texture = (float)q->texture;
	to->own = q->own;
}

// putBox in quad_batch.lua: a square quad that shows whole.
static void wl_put_box(wl_walk *walk, const wl_quad *q, double left, double top, double right,
	double bottom)
{
	wl_instance *to = wl_batch_next(walk, q->texture);

	wl_put_corners(to, q, left, top, right, bottom);
	to->centreX = (float)((left + right) * 0.5);
	to->centreY = (float)((top + bottom) * 0.5);
	to->innerX = (float)(fabs(right - left) * (walk->width * 0.5) * 0.5);
	to->innerY = (float)(fabs(bottom - top) * (walk->height * 0.5) * 0.5);
	to->radius = 0;
	to->band = 0;
	to->blur = 0;
	to->border = 0;
	to->clipLeft = 0;
	to->clipTop = 0;
	to->clipRight = 0;
	to->clipBottom = 0;
}

// putCut in quad_batch.lua: a quad with an edge of its own, cut against `box` and -- where the
// clip it is in is round there -- by the clip's own box.
static void wl_put_cut(wl_walk *walk, const wl_quad *q, const double drawn[4], const double box[4],
	const double clip[4], double radius, double band)
{
	wl_instance *to = wl_batch_next(walk, q->texture);
	double scaleX = walk->width * 0.5, scaleY = walk->height * 0.5;
	double halfX = fabs(box[2] - box[0]) * scaleX * 0.5;
	double halfY = fabs(box[3] - box[1]) * scaleY * 0.5;
	double limit = wl_min(halfX, halfY);

	wl_put_corners(to, q, drawn[0], drawn[1], drawn[2], drawn[3]);

	if (clip[2] > clip[0] && clip[1] > clip[3]) {
		limit = wl_min((clip[2] - clip[0]) * scaleX * 0.5, (clip[1] - clip[3]) * scaleY * 0.5);
	}

	radius = wl_min(radius, limit);

	to->centreX = (float)((box[0] + box[2]) * 0.5);
	to->centreY = (float)((box[1] + box[3]) * 0.5);
	to->innerX = (float)(halfX - radius);
	to->innerY = (float)(halfY - radius);
	to->clipLeft = (float)clip[0];
	to->clipTop = (float)clip[1];
	to->clipRight = (float)clip[2];
	to->clipBottom = (float)clip[3];
	to->radius = wl_half(radius);
	to->band = wl_half(band);
	to->blur = wl_half(q->blur);
	to->border = (uint8_t)wl_max(0, wl_min(255, floor(q->border + 0.5)));
}

static int wl_inside_corner(const wl_walk_clip *clip, double x, double y, double radius)
{
	double innerLeft = clip->boxLeft + radius, innerTop = clip->boxTop + radius;
	double innerRight = clip->boxRight - radius, innerBottom = clip->boxBottom - radius;

	if (x < clip->boxLeft || x > clip->boxRight || y < clip->boxTop || y > clip->boxBottom) return 0;

	double nearestX = x < innerLeft ? innerLeft : (x > innerRight ? innerRight : x);
	double nearestY = y < innerTop ? innerTop : (y > innerBottom ? innerBottom : y);
	double dx = x - nearestX, dy = y - nearestY;

	return dx * dx + dy * dy <= radius * radius + 0.001;
}

// insideRoundedClip in plugin/ui.lua.
static int wl_inside_clip(const wl_walk_clip *clip, double left, double top, double right, double bottom)
{
	double radius = wl_min(wl_min(clip->radius, (clip->boxRight - clip->boxLeft) * 0.5),
		(clip->boxBottom - clip->boxTop) * 0.5);

	if (radius <= 0) return 1;

	return wl_inside_corner(clip, left, top, radius) && wl_inside_corner(clip, right, top, radius)
		&& wl_inside_corner(clip, left, bottom, radius) && wl_inside_corner(clip, right, bottom, radius);
}

// clippedQuad in plugin/ui.lua: the quad, cut to the clip it is drawn in. Answers whether it was
// cut by the clip's round corners.
static int wl_clipped_quad(wl_walk *walk, const wl_walk_clip *clip, const wl_quad *q)
{
	double left = q->left, top = q->top, right = q->right, bottom = q->bottom;
	double grow = q->blur > 0 ? q->blur * 2 : q->spread;
	double drawnLeft = left - grow, drawnTop = top - grow;
	double drawnRight = right + grow, drawnBottom = bottom + grow;

	if (wl_max(drawnLeft, clip->left) >= wl_min(drawnRight, clip->right)
		|| wl_max(drawnTop, clip->top) >= wl_min(drawnBottom, clip->bottom)) {
		return 0;
	}

	double scaleX = 2 / walk->width, scaleY = 2 / walk->height;
	double radius = q->radius;
	double band = q->hasBand ? q->band : 1;
	int banded = q->hasBand;
	int cutRound = clip->radius > 0
		&& !wl_inside_clip(clip, drawnLeft, drawnTop, drawnRight, drawnBottom);
	double none[4] = { 0, 0, 0, 0 };

	if (q->blur > 0) {
		band = radius > 0 ? 1 / (2 * q->blur) : 0;
		banded = 1;
	}

	double box[4] = { left * scaleX - 1.0, 1.0 - top * scaleY, right * scaleX - 1.0, 1.0 - bottom * scaleY };

	if (!cutRound && drawnLeft >= clip->left && drawnTop >= clip->top && drawnRight <= clip->right
		&& drawnBottom <= clip->bottom) {
		if (!banded && !(radius > 0) && !(q->border > 0)) {
			wl_put_box(walk, q, box[0], box[1], box[2], box[3]);
			return 0;
		}

		double drawn[4] = { drawnLeft * scaleX - 1.0, 1.0 - drawnTop * scaleY,
			drawnRight * scaleX - 1.0, 1.0 - drawnBottom * scaleY };

		wl_put_cut(walk, q, drawn, box, none, radius, band);
		return 0;
	}

	double drawn[4] = { wl_max(drawnLeft, clip->left) * scaleX - 1.0,
		1.0 - wl_max(drawnTop, clip->top) * scaleY,
		wl_min(drawnRight, clip->right) * scaleX - 1.0,
		1.0 - wl_min(drawnBottom, clip->bottom) * scaleY };

	if (cutRound) {
		double round[4] = { clip->boxLeft * scaleX - 1.0, 1.0 - clip->boxTop * scaleY,
			clip->boxRight * scaleX - 1.0, 1.0 - clip->boxBottom * scaleY };

		wl_put_cut(walk, q, drawn, box, round, clip->radius, 1);
		return 1;
	}

	wl_put_cut(walk, q, drawn, box, none, radius, banded ? band : (radius > 0 ? 1 : 0));
	return 0;
}

// The glyphs of a run, line by line: generateTextQuads in plugin/ui.lua for a run nothing of is
// selected. A glyph crossing the edge of its pane is drawn after the ones inside it, as there. A
// glyph with no ink -- a space -- is no quad at all.
static void wl_text_quads(wl_walk *walk, const wl_walk_clip *clip, const wl_node *node,
	const wl_run_view *run, double x, double y, double z)
{
	if (run->glyphs == NULL) return;

	double reachX = run->width + run->height, reachY = run->height * 2;

	if (clip->left - (x + reachX) > 0 || (x - reachX) - clip->right > 0
		|| clip->top - (y + reachY) > 0 || (y - reachY) - clip->bottom > 0) {
		return;
	}

	double scaleX = 2 / walk->width, scaleY = 2 / walk->height;
	int tight = node->blur == 0 && clip->radius <= 0;
	int edges = 0;
	wl_quad q = { 0 };

	q.z = wl_depth(z);
	q.colour = wl_rgba(node->fgR, node->fgG, node->fgB, node->fgA);
	q.blur = node->blur;

	for (int pass = 0; pass < 2; pass++) {
		for (int32_t at = 0; at < run->lineCount; at++) {
			const wl_line *line = &run->lines[at];
			double originX = x;

			if (node->justify == 1) {
				originX = x + floor((node->width - line->width) / 2 + 0.5);
			} else if (node->justify == 2) {
				originX = x + node->width - line->width;
			}

			for (int32_t index = line->first; index < line->first + line->count; index++) {
				const wl_glyph *glyph = &run->glyphs[index];

				if (glyph->width <= 0) continue;

				q.left = floor(originX + glyph->x + 0.5);
				q.top = floor(y + glyph->y + 0.5);
				q.right = q.left + glyph->width;
				q.bottom = q.top + glyph->height;
				q.uv0 = glyph->uv0;
				q.uv1 = glyph->uv1;
				q.texture = glyph->texture;
				q.own = (uint8_t)glyph->own;

				if (!tight) {
					wl_clipped_quad(walk, clip, &q);
				} else if (q.left >= clip->left && q.top >= clip->top && q.right <= clip->right
					&& q.bottom <= clip->bottom) {
					if (pass == 0) {
						wl_put_box(walk, &q, q.left * scaleX - 1.0, 1.0 - q.top * scaleY,
							q.right * scaleX - 1.0, 1.0 - q.bottom * scaleY);
					}
				} else if (pass == 0) {
					edges = 1;
				} else {
					wl_clipped_quad(walk, clip, &q);
				}
			}
		}

		if (!edges) return;
	}
}

// shadowQuads and backgroundQuads in plugin/ui.lua: what is under a node's own canvas and text.
static void wl_box_quads(wl_walk *walk, const wl_walk_clip *clip, const wl_node *node, double x,
	double y, double z)
{
	if (node->shadowA > 0) {
		double blur = node->shadowBlur;
		wl_quad q = { 0 };

		q.left = x + node->shadowX;
		q.top = y + node->shadowY;
		q.right = x + node->shadowX + node->width;
		q.bottom = y + node->shadowY + node->height;
		q.z = wl_depth(z);
		q.colour = wl_rgba(node->shadowR, node->shadowG, node->shadowB, node->shadowA);
		q.uv1 = WL_UV_WHOLE;
		q.radius = node->radius;
		q.band = blur > 0 ? 1 / (2 * blur) : 1;
		q.hasBand = 1;
		q.spread = blur + 1;
		wl_clipped_quad(walk, clip, &q);
	}

	if (node->paint != 0) {
		wl_quad q = { 0 };

		q.left = x;
		q.top = y;
		q.right = x + node->width;
		q.bottom = y + node->height;
		q.z = wl_depth(z);
		q.colour = wl_rgba(node->bgR, node->bgG, node->bgB, node->bgA);
		q.texture = node->texture;
		q.uv0 = node->u0 | (uint32_t)node->v0 << 16;
		q.uv1 = node->u1 | (uint32_t)node->v1 << 16;
		q.radius = node->radius;
		q.blur = node->blur;
		wl_clipped_quad(walk, clip, &q);
	}
}

static void wl_border_side(wl_walk *walk, const wl_walk_clip *clip, wl_quad *q, double x, double y,
	double width, double height)
{
	if (width <= 0 || height <= 0) return;

	q->left = x;
	q->top = y;
	q->right = x + width;
	q->bottom = y + height;
	wl_clipped_quad(walk, clip, q);
}

// borderQuads in plugin/ui.lua: one ring where the four sides agree, and a quad a side otherwise.
static void wl_border_quads(wl_walk *walk, const wl_walk_clip *clip, const wl_node *node, double x,
	double y, double z)
{
	int32_t top = node->borderTop, right = node->borderRight;
	int32_t bottom = node->borderBottom, left = node->borderLeft;
	wl_quad q = { 0 };

	if (top <= 0 && right <= 0 && bottom <= 0 && left <= 0) return;

	q.colour = wl_rgba(node->borderR, node->borderG, node->borderB, node->borderA);
	q.uv1 = WL_UV_WHOLE;

	if (top > 0 && top == right && top == bottom && top == left) {
		q.z = z + 1;
		q.radius = node->radius;
		q.band = 1;
		q.hasBand = 1;
		q.border = top;
		wl_border_side(walk, clip, &q, x, y, node->width, node->height);
		return;
	}

	q.z = wl_depth(z + 1);
	q.blur = node->blur;
	wl_border_side(walk, clip, &q, x, y, node->width, top);
	wl_border_side(walk, clip, &q, x, y + node->height - bottom, node->width, bottom);
	wl_border_side(walk, clip, &q, x, y, left, node->height);
	wl_border_side(walk, clip, &q, x + node->width - right, y, right, node->height);
}

// scrollBarQuads in plugin/ui.lua and scrollBar.of in util/scroll_bar.lua: the track and the thumb of a box with something to scroll.
static void wl_bar_quads(wl_walk *walk, const wl_walk_clip *clip, const wl_node *node,
	const wl_bar *bar, double x, double y, double z)
{
	double left = x + node->width - bar->width;
	double ends = bar->ends;
	wl_quad q = { 0 };

	if (ends * 2 > node->height) ends = node->height * 0.5;

	double room = node->height - ends * 2;
	double thumb = room * (node->height / (node->height + bar->max));

	if (thumb < bar->least) thumb = bar->least;
	if (thumb > room) thumb = room;

	double span = room - thumb;
	double at = wl_min(wl_max(node->scroll / bar->max, 0), 1);
	double top = y + (ends + (span > 0 ? at * span : 0));

	q.left = left;
	q.top = y;
	q.right = left + bar->width;
	q.bottom = y + node->height;
	q.z = wl_depth(z);
	q.colour = wl_wrap(bar->r + bar->g * 256.0 + bar->b * 65536.0 + bar->a * 0.25 * 16777216.0);
	q.uv1 = WL_UV_WHOLE;

	// A thumb whose track the round corners of the pane cut is as round as they are.
	if (wl_clipped_quad(walk, clip, &q)) {
		q.radius = clip->radius;
		q.band = 1;
		q.hasBand = 1;
	}

	q.top = top;
	q.bottom = top + thumb;
	q.z = wl_depth(z + 1);
	q.colour = wl_rgba(bar->r, bar->g, bar->b, bar->a);
	wl_clipped_quad(walk, clip, &q);
}

// Canvas:rect in canvas.lua, for a canvas the walk stopped at: a rectangle in the room at the walk's
// x and y, cut by its clip. It is a plain colour, so it is in whatever run is open. Answers how many
// quads were written past the `quads` there are, which the caller has kept room for one more than.
EXPORT int wl_native_rect(uint32_t quads, uint32_t colour, wl_walk *walk, double x, double y,
	double width, double height, double radius)
{
	if (width <= 0 || height <= 0 || quads >= walk->capacity) return 0;

	const wl_walk_clip *clip = &walk->clip;
	double halfWidth = walk->width * 0.5, halfHeight = walk->height * 0.5;
	double left = walk->x + x, top = walk->y + y;
	double right = left + width, bottom = top + height;

	if (right <= clip->left || left >= clip->right || bottom <= clip->top || top >= clip->bottom) return 0;

	double box[4] = { left / halfWidth - 1.0, 1.0 - top / halfHeight, right / halfWidth - 1.0,
		1.0 - bottom / halfHeight };
	double drawn[4] = { wl_max(left, clip->left) / halfWidth - 1.0,
		1.0 - wl_max(top, clip->top) / halfHeight,
		wl_min(right, clip->right) / halfWidth - 1.0,
		1.0 - wl_min(bottom, clip->bottom) / halfHeight };
	double none[4] = { 0, 0, 0, 0 };
	wl_quad q = { 0 };

	q.z = wl_depth(walk->z);
	q.colour = colour;
	q.uv1 = WL_UV_WHOLE;
	walk->quads = quads;

	if (radius > 0) {
		wl_put_cut(walk, &q, drawn, box, none, radius, 1);
	} else {
		wl_put_box(walk, &q, drawn[0], drawn[1], drawn[2], drawn[3]);
	}

	return 1;
}

// Whether the batch has room for `quads` more, asked before a node draws any of them so that a
// walk that stopped for room starts the node again from nothing.
static int wl_walk_room(wl_walk *walk, uint32_t quads)
{
	walk->needed = quads;
	return walk->capacity - walk->quads >= quads;
}

// generateNodeQuads in plugin/ui.lua, for everything but the field with the caret: the quads of a
// laid out screen, written into the batch in the order the Lua walk writes them. What it cannot do
// itself it stops for and is called again after: see the WL_WALK_ constants.
EXPORT int wl_native_walk(wl_walk *walk)
{
	while (walk->top > 0) {
		wl_walk_level *level = &walk->levels[walk->top - 1];

		if (level->node == 0 || level->node > walk->nodeCount) return WL_WALK_BROKEN;

		const wl_node *node = &walk->nodes[level->node - 1];
		const wl_walk_clip *clip = &walk->levels[level->clip].own;

		if (level->phase == WL_LEVEL_ENTER) {
			const wl_element *element = wl_element_at(walk->blocks, node->element, walk->elementCount);

			if (walk->caretElement != 0 && node->element == walk->caretElement) {
				walk->node = level->node;
				walk->x = level->x;
				walk->y = level->y;
				walk->z = level->z;
				walk->clip = *clip;
				walk->top--;
				return WL_WALK_FIELD;
			}

			if (!wl_walk_room(walk, WL_NODE_QUADS)) return WL_WALK_QUADS;

			level->x = level->x + node->x;
			level->y = level->y + node->y;
			if (node->zIndex > level->z) level->z = node->zIndex;
			level->phase = WL_LEVEL_CANVAS;

			if (node->visible != 0) {
				wl_box_quads(walk, clip, node, level->x, level->y, level->z);

				if (element != NULL && element->oncanvas != 0) {
					walk->node = level->node;
					walk->x = level->x;
					walk->y = level->y;
					walk->z = level->z;
					walk->clip = *clip;
					return WL_WALK_CANVAS;
				}
			}
		}

		if (level->phase == WL_LEVEL_CANVAS) {
			if (node->visible != 0) {
				const wl_run_view *run = node->run != 0 ? walk->runViews[node->run - 1] : NULL;

				if (!wl_walk_room(walk, WL_NODE_QUADS + (run != NULL ? (uint32_t)run->count : 0))) {
					return WL_WALK_QUADS;
				}

				if (run != NULL) wl_text_quads(walk, clip, node, run, level->x, level->y, level->z);
				wl_border_quads(walk, clip, node, level->x, level->y, level->z);
			}

			if (node->scrolls != 0) {
				double right = level->x + node->width, bottom = level->y + node->height;

				level->own.left = wl_max(clip->left, level->x);
				level->own.top = wl_max(clip->top, level->y);
				level->own.right = wl_min(right, clip->right);
				level->own.bottom = wl_min(bottom, clip->bottom);
				level->own.radius = node->radius;
				level->own.boxLeft = level->x;
				level->own.boxTop = level->y;
				level->own.boxRight = right;
				level->own.boxBottom = bottom;
				level->clip = walk->top - 1;
				clip = &level->own;
			}

			level->cursor = 0;
			level->phase = WL_LEVEL_CHILDREN;
		}

		if (level->phase == WL_LEVEL_CHILDREN) {
			if (level->cursor < node->childCount) {
				if (walk->top >= walk->levelCapacity) return WL_WALK_LEVELS;

				wl_walk_level *below = level + 1;

				below->node = walk->childIndices[node->firstChild + level->cursor - 1];
				below->phase = WL_LEVEL_ENTER;
				below->x = level->x;
				below->y = level->y;
				below->z = level->z;
				below->clip = level->clip;
				level->cursor++;
				walk->top++;
				continue;
			}

			level->phase = WL_LEVEL_LEAVE;
		}

		if (node->scrolls == 1 && node->visible != 0) {
			const wl_bar *bar = &walk->bars[level->node - 1];

			if (bar->width > 0 && bar->max > 0 && bar->a > 0) {
				if (!wl_walk_room(walk, WL_BAR_QUADS)) return WL_WALK_QUADS;
				wl_bar_quads(walk, clip, node, bar, level->x, level->y, level->z);
			}
		}

		walk->top--;
	}

	return WL_WALK_DONE;
}

// The offsets of every field the build and solve read or write, plus the sizes of the
// structs they walk, so src/init.lua can refuse the library when its cdef and this file
// disagree. Filling names/values rather than returning a struct keeps the check itself
// free of any layout assumption.
static const struct {
	const char *name;
	size_t value;
} FIELDS[] = {
#define WL_FIELD(kind, name) { #kind "." #name, offsetof(kind, name) }
	{ "sizeof wl_node", sizeof(wl_node) },
	WL_FIELD(wl_node, wantWidth),
	WL_FIELD(wl_node, wantHeight),
	WL_FIELD(wl_node, bgR),
	WL_FIELD(wl_node, bgG),
	WL_FIELD(wl_node, bgB),
	WL_FIELD(wl_node, bgA),
	WL_FIELD(wl_node, borderR),
	WL_FIELD(wl_node, borderG),
	WL_FIELD(wl_node, borderB),
	WL_FIELD(wl_node, borderA),
	WL_FIELD(wl_node, u0),
	WL_FIELD(wl_node, v0),
	WL_FIELD(wl_node, u1),
	WL_FIELD(wl_node, v1),
	WL_FIELD(wl_node, gap),
	WL_FIELD(wl_node, zIndex),
	WL_FIELD(wl_node, paddingTop),
	WL_FIELD(wl_node, paddingRight),
	WL_FIELD(wl_node, paddingBottom),
	WL_FIELD(wl_node, paddingLeft),
	WL_FIELD(wl_node, marginTop),
	WL_FIELD(wl_node, marginRight),
	WL_FIELD(wl_node, marginBottom),
	WL_FIELD(wl_node, marginLeft),
	WL_FIELD(wl_node, top),
	WL_FIELD(wl_node, left),
	WL_FIELD(wl_node, right),
	WL_FIELD(wl_node, bottom),
	WL_FIELD(wl_node, borderTop),
	WL_FIELD(wl_node, borderRight),
	WL_FIELD(wl_node, borderBottom),
	WL_FIELD(wl_node, borderLeft),
	WL_FIELD(wl_node, fgR),
	WL_FIELD(wl_node, fgG),
	WL_FIELD(wl_node, fgB),
	WL_FIELD(wl_node, fgA),
	WL_FIELD(wl_node, texture),
	WL_FIELD(wl_node, font),
	WL_FIELD(wl_node, bright),
	WL_FIELD(wl_node, radius),
	WL_FIELD(wl_node, blur),
	WL_FIELD(wl_node, shadowX),
	WL_FIELD(wl_node, shadowY),
	WL_FIELD(wl_node, shadowBlur),
	WL_FIELD(wl_node, shadowR),
	WL_FIELD(wl_node, shadowG),
	WL_FIELD(wl_node, shadowB),
	WL_FIELD(wl_node, shadowA),
	WL_FIELD(wl_node, styleFlags),
	WL_FIELD(wl_node, widthUnit),
	WL_FIELD(wl_node, heightUnit),
	WL_FIELD(wl_node, direction),
	WL_FIELD(wl_node, align),
	WL_FIELD(wl_node, justify),
	WL_FIELD(wl_node, position),
	WL_FIELD(wl_node, visible),
	WL_FIELD(wl_node, paint),
	WL_FIELD(wl_node, fontFamily),
	WL_FIELD(wl_node, fontSize),
	WL_FIELD(wl_node, fontWeight),
	WL_FIELD(wl_node, fontItalic),
	WL_FIELD(wl_node, ellipsis),
	WL_FIELD(wl_node, style),
	WL_FIELD(wl_node, scrolls),
	WL_FIELD(wl_node, scroll),
	WL_FIELD(wl_node, run),
	WL_FIELD(wl_node, runId),
	WL_FIELD(wl_node, element),
	WL_FIELD(wl_node, thumb),
	WL_FIELD(wl_node, x),
	WL_FIELD(wl_node, y),
	WL_FIELD(wl_node, width),
	WL_FIELD(wl_node, height),
	WL_FIELD(wl_node, firstChild),
	WL_FIELD(wl_node, childCount),
	{ "sizeof wl_style", sizeof(wl_style) },
	WL_FIELD(wl_style, wantWidth),
	WL_FIELD(wl_style, wantHeight),
	WL_FIELD(wl_style, bgR),
	WL_FIELD(wl_style, bgG),
	WL_FIELD(wl_style, bgB),
	WL_FIELD(wl_style, bgA),
	WL_FIELD(wl_style, borderR),
	WL_FIELD(wl_style, borderG),
	WL_FIELD(wl_style, borderB),
	WL_FIELD(wl_style, borderA),
	WL_FIELD(wl_style, u0),
	WL_FIELD(wl_style, v0),
	WL_FIELD(wl_style, u1),
	WL_FIELD(wl_style, v1),
	WL_FIELD(wl_style, gap),
	WL_FIELD(wl_style, zIndex),
	WL_FIELD(wl_style, paddingTop),
	WL_FIELD(wl_style, paddingRight),
	WL_FIELD(wl_style, paddingBottom),
	WL_FIELD(wl_style, paddingLeft),
	WL_FIELD(wl_style, marginTop),
	WL_FIELD(wl_style, marginRight),
	WL_FIELD(wl_style, marginBottom),
	WL_FIELD(wl_style, marginLeft),
	WL_FIELD(wl_style, top),
	WL_FIELD(wl_style, left),
	WL_FIELD(wl_style, right),
	WL_FIELD(wl_style, bottom),
	WL_FIELD(wl_style, borderTop),
	WL_FIELD(wl_style, borderRight),
	WL_FIELD(wl_style, borderBottom),
	WL_FIELD(wl_style, borderLeft),
	WL_FIELD(wl_style, fgR),
	WL_FIELD(wl_style, fgG),
	WL_FIELD(wl_style, fgB),
	WL_FIELD(wl_style, fgA),
	WL_FIELD(wl_style, texture),
	WL_FIELD(wl_style, font),
	WL_FIELD(wl_style, bright),
	WL_FIELD(wl_style, radius),
	WL_FIELD(wl_style, blur),
	WL_FIELD(wl_style, shadowX),
	WL_FIELD(wl_style, shadowY),
	WL_FIELD(wl_style, shadowBlur),
	WL_FIELD(wl_style, shadowR),
	WL_FIELD(wl_style, shadowG),
	WL_FIELD(wl_style, shadowB),
	WL_FIELD(wl_style, shadowA),
	WL_FIELD(wl_style, flags),
	WL_FIELD(wl_style, widthUnit),
	WL_FIELD(wl_style, heightUnit),
	WL_FIELD(wl_style, direction),
	WL_FIELD(wl_style, align),
	WL_FIELD(wl_style, justify),
	WL_FIELD(wl_style, position),
	WL_FIELD(wl_style, visible),
	WL_FIELD(wl_style, paint),
	WL_FIELD(wl_style, fontFamily),
	WL_FIELD(wl_style, fontSize),
	WL_FIELD(wl_style, fontWeight),
	WL_FIELD(wl_style, fontItalic),
	WL_FIELD(wl_style, ellipsis),
	WL_FIELD(wl_style, barWidth),
	WL_FIELD(wl_style, barLeast),
	WL_FIELD(wl_style, barEnds),
	WL_FIELD(wl_style, barR),
	WL_FIELD(wl_style, barG),
	WL_FIELD(wl_style, barB),
	WL_FIELD(wl_style, barA),
	{ "sizeof wl_element", sizeof(wl_element) },
	WL_FIELD(wl_element, baseStyle),
	WL_FIELD(wl_element, hoverStyle),
	WL_FIELD(wl_element, activeStyle),
	WL_FIELD(wl_element, focusStyle),
	WL_FIELD(wl_element, text),
	WL_FIELD(wl_element, name),
	WL_FIELD(wl_element, inputValue),
	WL_FIELD(wl_element, run),
	WL_FIELD(wl_element, valueRun),
	WL_FIELD(wl_element, childFirst),
	WL_FIELD(wl_element, childLast),
	WL_FIELD(wl_element, childCount),
	WL_FIELD(wl_element, nextSibling),
	WL_FIELD(wl_element, onclick),
	WL_FIELD(wl_element, onmousemove),
	WL_FIELD(wl_element, onmousedown),
	WL_FIELD(wl_element, onmouseup),
	WL_FIELD(wl_element, ondblclick),
	WL_FIELD(wl_element, oninput),
	WL_FIELD(wl_element, onsubmit),
	WL_FIELD(wl_element, onchange),
	WL_FIELD(wl_element, onpress),
	WL_FIELD(wl_element, onpressend),
	WL_FIELD(wl_element, onscroll),
	WL_FIELD(wl_element, oncontextmenu),
	WL_FIELD(wl_element, ondrop),
	WL_FIELD(wl_element, oncanvas),
	WL_FIELD(wl_element, userdata),
	WL_FIELD(wl_element, scrollOffset),
	WL_FIELD(wl_element, maxLines),
	WL_FIELD(wl_element, sliderValue),
	WL_FIELD(wl_element, min),
	WL_FIELD(wl_element, max),
	WL_FIELD(wl_element, resizeEdge),
	WL_FIELD(wl_element, resizeGrab),
	WL_FIELD(wl_element, fontId),
	WL_FIELD(wl_element, flags),
	WL_FIELD(wl_element, index),
	WL_FIELD(wl_element, frame),
	{ "sizeof wl_record", sizeof(wl_record) },
	WL_FIELD(wl_record, style),
	WL_FIELD(wl_record, over),
	WL_FIELD(wl_record, flags),
	WL_FIELD(wl_record, runId),
	WL_FIELD(wl_record, valueRunId),
	WL_FIELD(wl_record, font),
	WL_FIELD(wl_record, maxLines),
	WL_FIELD(wl_record, scroll),
	WL_FIELD(wl_record, sliderValue),
	WL_FIELD(wl_record, min),
	WL_FIELD(wl_record, max),
	{ "sizeof wl_bar", sizeof(wl_bar) },
	WL_FIELD(wl_bar, max),
	WL_FIELD(wl_bar, width),
	WL_FIELD(wl_bar, least),
	WL_FIELD(wl_bar, ends),
	WL_FIELD(wl_bar, r),
	WL_FIELD(wl_bar, g),
	WL_FIELD(wl_bar, b),
	WL_FIELD(wl_bar, a),
	{ "sizeof wl_run_info", sizeof(wl_run_info) },
	WL_FIELD(wl_run_info, width),
	WL_FIELD(wl_run_info, height),
	WL_FIELD(wl_run_info, id),
	WL_FIELD(wl_run_info, lineCount),
	{ "sizeof wl_solver_level", sizeof(wl_solver_level) },
	WL_FIELD(wl_solver_level, index),
	WL_FIELD(wl_solver_level, cursor),
	WL_FIELD(wl_solver_level, visible),
	WL_FIELD(wl_solver_level, autoCount),
	WL_FIELD(wl_solver_level, placed),
	WL_FIELD(wl_solver_level, phase),
	WL_FIELD(wl_solver_level, mainSet),
	WL_FIELD(wl_solver_level, mainRow),
	WL_FIELD(wl_solver_level, row),
	WL_FIELD(wl_solver_level, parentWidth),
	WL_FIELD(wl_solver_level, parentHeight),
	WL_FIELD(wl_solver_level, main),
	WL_FIELD(wl_solver_level, width),
	WL_FIELD(wl_solver_level, height),
	WL_FIELD(wl_solver_level, contentWidth),
	WL_FIELD(wl_solver_level, contentHeight),
	WL_FIELD(wl_solver_level, containerMain),
	WL_FIELD(wl_solver_level, containerCross),
	WL_FIELD(wl_solver_level, autoMain),
	WL_FIELD(wl_solver_level, totalMain),
	WL_FIELD(wl_solver_level, offset),
	WL_FIELD(wl_solver_level, spacing),
	WL_FIELD(wl_solver_level, aux),
	{ "sizeof wl_glyph", sizeof(wl_glyph) },
	WL_FIELD(wl_glyph, x),
	WL_FIELD(wl_glyph, y),
	WL_FIELD(wl_glyph, width),
	WL_FIELD(wl_glyph, height),
	WL_FIELD(wl_glyph, uv0),
	WL_FIELD(wl_glyph, uv1),
	WL_FIELD(wl_glyph, texture),
	WL_FIELD(wl_glyph, own),
	{ "sizeof wl_line", sizeof(wl_line) },
	WL_FIELD(wl_line, first),
	WL_FIELD(wl_line, count),
	WL_FIELD(wl_line, width),
	{ "sizeof wl_run_view", sizeof(wl_run_view) },
	WL_FIELD(wl_run_view, glyphs),
	WL_FIELD(wl_run_view, lines),
	WL_FIELD(wl_run_view, width),
	WL_FIELD(wl_run_view, height),
	WL_FIELD(wl_run_view, count),
	WL_FIELD(wl_run_view, lineCount),
	{ "sizeof wl_instance", sizeof(wl_instance) },
	WL_FIELD(wl_instance, c0x),
	WL_FIELD(wl_instance, c0y),
	WL_FIELD(wl_instance, c1x),
	WL_FIELD(wl_instance, c1y),
	WL_FIELD(wl_instance, c2x),
	WL_FIELD(wl_instance, c2y),
	WL_FIELD(wl_instance, c3x),
	WL_FIELD(wl_instance, c3y),
	WL_FIELD(wl_instance, centreX),
	WL_FIELD(wl_instance, centreY),
	WL_FIELD(wl_instance, innerX),
	WL_FIELD(wl_instance, innerY),
	WL_FIELD(wl_instance, texture),
	WL_FIELD(wl_instance, z),
	WL_FIELD(wl_instance, rgba),
	WL_FIELD(wl_instance, u0),
	WL_FIELD(wl_instance, v0),
	WL_FIELD(wl_instance, u1),
	WL_FIELD(wl_instance, v1),
	WL_FIELD(wl_instance, radius),
	WL_FIELD(wl_instance, band),
	WL_FIELD(wl_instance, blur),
	WL_FIELD(wl_instance, own),
	WL_FIELD(wl_instance, border),
	WL_FIELD(wl_instance, clipLeft),
	WL_FIELD(wl_instance, clipTop),
	WL_FIELD(wl_instance, clipRight),
	WL_FIELD(wl_instance, clipBottom),
	{ "sizeof wl_walk_clip", sizeof(wl_walk_clip) },
	WL_FIELD(wl_walk_clip, left),
	WL_FIELD(wl_walk_clip, top),
	WL_FIELD(wl_walk_clip, right),
	WL_FIELD(wl_walk_clip, bottom),
	WL_FIELD(wl_walk_clip, radius),
	WL_FIELD(wl_walk_clip, boxLeft),
	WL_FIELD(wl_walk_clip, boxTop),
	WL_FIELD(wl_walk_clip, boxRight),
	WL_FIELD(wl_walk_clip, boxBottom),
	{ "sizeof wl_walk_level", sizeof(wl_walk_level) },
	WL_FIELD(wl_walk_level, node),
	WL_FIELD(wl_walk_level, cursor),
	WL_FIELD(wl_walk_level, phase),
	WL_FIELD(wl_walk_level, clip),
	WL_FIELD(wl_walk_level, x),
	WL_FIELD(wl_walk_level, y),
	WL_FIELD(wl_walk_level, z),
	WL_FIELD(wl_walk_level, own),
	{ "sizeof wl_walk", sizeof(wl_walk) },
	WL_FIELD(wl_walk, nodes),
	WL_FIELD(wl_walk, childIndices),
	WL_FIELD(wl_walk, bars),
	WL_FIELD(wl_walk, runViews),
	WL_FIELD(wl_walk, blocks),
	WL_FIELD(wl_walk, instances),
	WL_FIELD(wl_walk, batchRuns),
	WL_FIELD(wl_walk, levels),
	WL_FIELD(wl_walk, width),
	WL_FIELD(wl_walk, height),
	WL_FIELD(wl_walk, texture),
	WL_FIELD(wl_walk, x),
	WL_FIELD(wl_walk, y),
	WL_FIELD(wl_walk, z),
	WL_FIELD(wl_walk, clip),
	WL_FIELD(wl_walk, nodeCount),
	WL_FIELD(wl_walk, elementCount),
	WL_FIELD(wl_walk, caretElement),
	WL_FIELD(wl_walk, capacity),
	WL_FIELD(wl_walk, quads),
	WL_FIELD(wl_walk, runCount),
	WL_FIELD(wl_walk, levelCapacity),
	WL_FIELD(wl_walk, top),
	WL_FIELD(wl_walk, node),
	WL_FIELD(wl_walk, needed)
#undef WL_FIELD
};

EXPORT size_t wl_native_fields(const char **names, size_t *values, size_t capacity)
{
	size_t count = sizeof(FIELDS) / sizeof(FIELDS[0]);
	size_t at;

	for (at = 0; at < count && at < capacity; at++) {
		names[at] = FIELDS[at].name;
		values[at] = FIELDS[at].value;
	}

	return count;
}
