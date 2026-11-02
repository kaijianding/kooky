# 侧栏拖拽抖动：问题与修复方案

## 问题

拖拽左侧栏或右侧栏的调宽边框时，整个窗口内容区域会出现明显抖动：

- 侧栏边框来回跳动；
- 终端内容和底部状态栏一起抖动；
- 部分修复版本中，拖拽期间终端宽度被错误冻结；
- 右侧栏虽然新增了调宽能力，但存在与左侧栏相同的抖动风险。

问题在增大侧栏宽度时最明显，因为调宽手柄位于正在改变宽度的侧栏视图内部。

## 根因

### 1. 拖拽手柄使用了会移动的局部坐标系

调宽手柄位于可变宽度的侧栏内部。原来的 `DragGesture` 使用 SwiftUI 默认的局部坐标系。侧栏宽度每次变化都会改变手柄父视图的布局，因此拖拽仍在进行时，手柄自身的局部坐标系也在移动。

形成反馈回路：

```text
鼠标移动
  -> 侧栏宽度变化
  -> 手柄局部坐标系移动
  -> 拖拽 translation 发生变化
  -> 侧栏宽度再次变化
```

最终表现为调宽边框来回跳动。

### 2. 拖拽期间终端尺寸传播过于频繁

侧栏宽度变化会改变 pane-tree host 的 frame。每一个中间 frame 都可能向 libghostty 传播新的终端尺寸，从而反复触发 `ghostty_surface_set_size` 和 `SIGWINCH`。

拖拽尚未结束时持续进行终端重排，会导致终端重绘、shell 重新布局和内容闪烁。

### 3. 窗口最小宽度更新与拖拽更新耦合

侧栏宽度变化还会重新计算窗口最小宽度。如果每一帧都因为最小宽度变化扩张 `NSWindow`，就会触发整窗 AppKit 重绘，并与 SwiftUI 布局更新竞争，放大抖动。

## 修复方案

### 使用稳定的全局坐标系

左右两个调宽手势都显式使用全局坐标系：

```swift
DragGesture(minimumDistance: 0, coordinateSpace: .global)
```

侧栏宽度仍然跟随鼠标位移变化，但计算不再依赖会随侧栏移动的局部坐标系。

### 拖拽期间暂停终端尺寸传播

`WorkspaceStore.isSidebarResizing` 标记交互式调宽的生命周期。

拖拽开始时，相关终端引擎调用：

```swift
engine.beginSizePropagationSuspension()
```

拖拽结束时，对拖拽开始时捕获的同一批引擎调用：

```swift
engine.endSizePropagationSuspension()
engine.flushSize()
```

这样可以让终端视图的 frame 在拖拽过程中实时变化，但不会在每个中间 frame 都向 libghostty 传播尺寸。最终尺寸只在释放鼠标时统一提交。

引擎已有引用计数式 suspension 机制，因此可以与 pane 分割线拖拽、状态栏高度变化等其他尺寸暂停逻辑安全叠加。

### 拖拽过程中不扩张窗口 frame

`ContentView` 向窗口控制器传递两个独立的布局参数：

```swift
onWindowLayoutChange(expandIfNeeded: Bool, animate: Bool)
```

调用策略如下：

| 事件 | `expandIfNeeded` | `animate` |
|---|---:|---:|
| 侧栏模式切换 | `true` | `true` |
| pane 树最小宽度变化 | `true` | `false` |
| 侧栏拖拽中的宽度变化 | `false` | `false` |

离散布局变化仍然可以正确更新窗口最小宽度并按需扩张窗口；交互式拖拽过程中则不会每帧调用 `NSWindow.setFrame`。

### 终端区域保持实时宽度变化

最终方案没有冻结终端 frame，也没有冻结终端起点。终端区域的宽度和水平位置始终跟随当前侧栏宽度变化，因此用户可以实时看到宽度调整结果。

暂停的只是向 libghostty 传播终端尺寸，而不是 SwiftUI/AppKit 中终端区域本身的布局。

## 右侧栏拖拽支持

右侧栏复用左侧栏的调宽模型：

- full 模式下允许从左边缘拖拽；
- 使用独立的 `rightSidebarWidth` 状态；
- 限制在设计最小宽度与最大宽度之间；
- 宽度写入窗口持久化状态；
- 右侧栏宽度参与窗口最小宽度计算；
- compact 和 hidden 模式仍使用固定宽度或不显示。

## 方案取舍

### 冻结终端 frame

不采用。该方案可以避免部分 surface 重排，但会让终端内容宽度在拖拽期间保持不变，用户看不到实时调宽结果。最终方案只暂停终端尺寸传播，保留终端区域实时布局。

### 将调宽手柄移出侧栏布局树

不需要。切换到全局坐标系后，现有手柄结构即可避免反馈回路，能够保持当前命中区域和鼠标指针行为，改动更小。

### 每帧将窗口扩张到新的最小宽度

不采用。每帧 `setFrame` 会触发整窗重绘，并重新引入终端和 SwiftUI/AppKit 布局之间的竞争。

## 修改范围

- `Sources/KookyKit/App/AgentMonitor.swift`
  - 右侧栏宽度策略和左边缘调宽手柄；
  - 全局坐标拖拽；
  - 拖拽期间暂停尺寸传播并在结束时 flush。
- `Sources/KookyKit/Sidebar/SidebarView.swift`
  - 左侧栏全局坐标拖拽；
  - 拖拽期间暂停尺寸传播并在结束时 flush。
- `Sources/KookyKit/App/ContentView.swift`
  - 终端区域实时宽度计算；
  - 明确窗口布局变化的扩张与动画语义；
  - 拖拽过程中不扩张窗口。
- `Sources/KookyKit/App/KookyWindowController.swift`
  - 右侧栏宽度参与窗口最小宽度计算；
  - 分离 `expandIfNeeded` 与 `animate` 控制。
- `Sources/KookyKit/Sessions/WorkspaceStore.swift`
  - 增加并持久化右侧栏宽度；
  - 维护共享的侧栏调宽生命周期状态。
- `Tests/KookyKitTests/KookyWindowLayoutTests.swift`
  - 覆盖右侧栏调宽后的窗口最小宽度；
  - 覆盖拖拽期间窗口不会被最小宽度逻辑强制移动。

## 验证

- `swift build` 通过。
- `KookyWindowLayoutTests` 通过，21 个测试、0 个失败。
- 手工验证确认：
  - 左侧栏调宽平滑；
  - 右侧栏调宽平滑；
  - 终端宽度实时变化；
  - 调宽边框不再来回跳动；
  - 整个窗口内容区域不再出现可见抖动。

## 范围说明

本次改动不改变 pane 分割行为、终端渲染逻辑、shell 语义或已有工作区布局；仅增加右侧栏宽度状态，并调整侧栏拖拽坐标处理、终端尺寸传播时机和窗口最小宽度更新策略。
