/*
 * The layout build and solve, in C, for the interpreter.
 *
 * Direct translations of Screen:fromElement's build (build, add, sizeToRun, pushChildren,
 * applyOver, lighten) and solveTree in wonderland's src/layout.lua: the same order of
 * operations and the same arithmetic, so the nodes, records, bars and boxes come out
 * bit-for-bit the same. They exist because every FFI field access is a call into C from
 * the interpreter, which is where the JIT is absent (iOS, BEAT_INTERP=1). With the JIT on
 * the Lua walk compiles to plain loads and stays the one that runs.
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

	int32_t barWidth, barLeast;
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
	int32_t width, least;
	uint8_t r, g, b, a;
} wl_bar;

// What one node contributes to the slider phase, read from the live element by the Lua
// module before each solve: the element's SLIDE flag and the three doubles its arithmetic
// reads. The record array only keeps them as float32, which is not the value the Lua walk
// reads.
typedef struct {
	double value, min, max;
	uint32_t slide;
} wl_solver_slider;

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
	WL_E_SCROLLS = 16,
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
EXPORT int wl_native_solve(wl_node *nodes, const uint32_t *childIndices, wl_bar *bars,
	const wl_solver_slider *sliders, wl_solver_level *levels, uint32_t root,
	double width, double height, uint32_t capacity)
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
			const wl_solver_slider *slider = &sliders[index - 1];

			if (slider->slide != 0 && node->childCount > 0) {
				double range = slider->max - slider->min;
				double at1 = range != 0 ? (slider->value - slider->min) / range : 0;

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
// mapping's inputs. Returns 0, or a nonzero status when the tree does not fit the arrays.
EXPORT int wl_native_build(wl_node *nodes, uint32_t *childIndices, wl_bar *bars,
	wl_record *records, const wl_style *styles, wl_element *const *blocks,
	const wl_run_info *runInfo, uint32_t runCount, uint32_t rootElement,
	uint32_t elementCount, uint32_t *buildElement, uint32_t *buildParent,
	uint32_t *buildSlot, uint32_t *out, uint32_t *runNodes, uint32_t *runHandles,
	uint32_t capacity)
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

				if (next > capacity || child == 0 || child > elementCount) return 1;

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
EXPORT int wl_native_mark(wl_node *nodes, const uint32_t *childIndices,
	wl_element *const *blocks, uint32_t elementCount, uint32_t *markIndex,
	double *markX, double *markY, int32_t *markZ, uint32_t *hitElement,
	int32_t *hitZ, uint32_t *hitOrder, uint8_t *hitStyles, uint32_t *pointerHovered,
	double *out, uint32_t index, double x, double y, double parentX, double parentY,
	int32_t pressed, uint32_t capacity)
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
EXPORT int wl_native_hover(const wl_node *nodes, const uint32_t *childIndices,
	wl_element *const *blocks, uint32_t elementCount, uint32_t *stackIndex,
	double *stackX, double *stackY, int32_t *stackZ, uint32_t *hitIndex,
	double *hitX, double *hitY, int32_t *hitZ, uint32_t *hitOrder, double *out,
	uint32_t root, double x, double y, uint32_t capacity)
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
	WL_FIELD(wl_bar, r),
	WL_FIELD(wl_bar, g),
	WL_FIELD(wl_bar, b),
	WL_FIELD(wl_bar, a),
	{ "sizeof wl_run_info", sizeof(wl_run_info) },
	WL_FIELD(wl_run_info, width),
	WL_FIELD(wl_run_info, height),
	WL_FIELD(wl_run_info, id),
	WL_FIELD(wl_run_info, lineCount),
	{ "sizeof wl_solver_slider", sizeof(wl_solver_slider) },
	WL_FIELD(wl_solver_slider, value),
	WL_FIELD(wl_solver_slider, min),
	WL_FIELD(wl_solver_slider, max),
	WL_FIELD(wl_solver_slider, slide),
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
	WL_FIELD(wl_solver_level, aux)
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
