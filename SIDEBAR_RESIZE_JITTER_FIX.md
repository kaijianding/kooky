# Sidebar Resize Jitter: Problem and Fix

## Problem

Dragging the left or right sidebar resize handle caused visible jitter across the entire content area:

- the sidebar resize border moved back and forth;
- the terminal surface and its bottom status bar visibly shook;
- in some iterations the terminal width stayed frozen during the drag;
- resizing the right sidebar had the same underlying risk as resizing the left sidebar.

The issue was most visible while increasing a sidebar's width, because the resize handle itself was inside the view whose width was changing.

## Root Causes

### 1. Local drag coordinates moved with the resize handle

The resize handle is mounted inside the resizable sidebar. The original `DragGesture` used SwiftUI's default local coordinate space. Every width update changed the handle's parent layout, so the gesture's local geometry moved while the gesture was still calculating `translation`.

That created a feedback loop:

```text
pointer movement
  -> sidebar width changes
  -> handle local coordinate space moves
  -> drag translation changes
  -> sidebar width changes again
```

The result was border oscillation.

### 2. Terminal size propagation was too eager during an interactive drag

A sidebar width update changes the pane-tree host frame. Each intermediate frame could propagate a new terminal size to libghostty. That can trigger repeated `ghostty_surface_set_size` / `SIGWINCH` activity while the user is still dragging, causing terminal redraw and shell reflow flicker.

### 3. Window minimum-size enforcement was coupled to drag updates

Sidebar width changes also recomputed the window minimum width. Expanding the window frame during every drag update caused full-window AppKit redraws and competed with SwiftUI layout updates.

## Fix

### Use a stable global coordinate space

Both resize gestures now explicitly use the global coordinate space:

```swift
DragGesture(minimumDistance: 0, coordinateSpace: .global)
```

The sidebar width still follows the pointer translation, but the calculation no longer depends on a coordinate system that moves with the sidebar.

### Suspend terminal size propagation during the drag

`WorkspaceStore.isSidebarResizing` marks the interactive resize interval. At drag start, the affected terminal engines call:

```swift
engine.beginSizePropagationSuspension()
```

At drag end, the same captured engines call `endSizePropagationSuspension()` and flush the final size once. This keeps the terminal frame responsive while preventing an intermediate SIGWINCH storm.

The suspension is reference-counted by the engine, so it composes with existing pane-divider and status-bar size suspensions.

### Keep window-frame changes out of the drag path

`ContentView` reports layout changes with two independent flags:

```swift
onWindowLayoutChange(expandIfNeeded: Bool, animate: Bool)
```

The call policy is:

| Event | `expandIfNeeded` | `animate` |
|---|---:|---:|
| Sidebar mode change | `true` | `true` |
| Pane-tree minimum-width change | `true` | `false` |
| Sidebar width change during drag | `false` | `false` |

This preserves minimum-size enforcement for discrete layout changes, while preventing `NSWindow.setFrame` from running on every drag frame.

### Keep the terminal frame live

The terminal frame is **not** frozen during the drag. Its width and horizontal offset continue to follow the current sidebar widths, so the user sees the actual live resize result. Only terminal size propagation to libghostty is deferred until the drag completes.

## Files Changed

- `Sources/KookyKit/App/AgentMonitor.swift`
  - right-sidebar width policy and leading resize handle;
  - global-coordinate drag gesture;
  - engine suspension and final flush.
- `Sources/KookyKit/Sidebar/SidebarView.swift`
  - global-coordinate left-sidebar drag gesture;
  - engine suspension and final flush.
- `Sources/KookyKit/App/ContentView.swift`
  - live terminal frame calculation;
  - explicit window-layout change semantics;
  - no window expansion during interactive drag.
- `Sources/KookyKit/App/KookyWindowController.swift`
  - right-sidebar width included in minimum-window-width calculation;
  - separate `expandIfNeeded` and `animate` controls.
- `Sources/KookyKit/Sessions/WorkspaceStore.swift`
  - persisted right-sidebar width;
  - shared resize lifecycle state.
- `Tests/KookyKitTests/KookyWindowLayoutTests.swift`
  - right-sidebar minimum-width coverage;
  - regression coverage ensuring minimum-size assignment does not move the window during drag.

## Alternatives Considered

### Freeze the terminal frame during the drag

Rejected. It removed one source of visual movement but made the terminal content width appear stuck until mouse-up. The final implementation keeps the terminal frame live and defers only libghostty size propagation.

### Move the resize handle outside the sidebar layout

Not required after switching to global coordinates. Keeping the existing handle structure minimizes view hierarchy changes and preserves the current hit target and cursor behavior.

### Expand the window to the new minimum on every drag frame

Rejected. It causes repeated full-window redraws and reintroduces the original jitter under narrow-window conditions.

## Verification

- `swift build` passes.
- `KookyWindowLayoutTests` passes: 21 tests, 0 failures.
- Manual verification confirms:
  - left-sidebar resizing is smooth;
  - right-sidebar resizing is smooth;
  - terminal width changes live;
  - the resize border no longer oscillates;
  - no visible full-content-area jitter remains.

## Scope

This change does not alter pane split behavior, terminal rendering, shell semantics, or persisted workspace layout beyond the new right-sidebar width value. The fix is limited to sidebar resize coordinate handling, terminal size-propagation timing, and window minimum-size updates.
