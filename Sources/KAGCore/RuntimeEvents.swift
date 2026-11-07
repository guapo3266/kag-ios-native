import Foundation

/// Animated property values of one stage node.
public struct AnimationFrame: Codable, Equatable {
    public var x: Double?
    public var y: Double?
    public var width: Double?
    public var height: Double?
    public var opacity: Double?
    public var rotation: Double?
    public var scale: Double?

    public init(x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil,
                opacity: Double? = nil, rotation: Double? = nil, scale: Double? = nil) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.opacity = opacity
        self.rotation = rotation
        self.scale = scale
    }
}

/// Stage node identifiers used by animation requests.
/// `image:<id>`, `chara:<name>`, `ptext:<id>`, `button:<id>`, `layer:<name>`, `message:<n>`.
public typealias StageNodeID = String

public struct AnimationTarget: Equatable {
    public var node: StageNodeID
    public var to: AnimationFrame

    public init(node: StageNodeID, to: AnimationFrame) {
        self.node = node
        self.to = to
    }
}

/// `[anim]`, `[chara_move]`, automatic chara repositioning.
public struct AnimationRequest: Equatable {
    public var id: Int
    public var targets: [AnimationTarget]
    /// Milliseconds.
    public var duration: Double
    /// jQuery easing name (`linear`, `swing`, `easeInQuad`, ...).
    public var easing: String

    public init(id: Int, targets: [AnimationTarget], duration: Double, easing: String) {
        self.id = id
        self.targets = targets
        self.duration = duration
        self.easing = easing
    }
}

/// `[kanim]` keyframe animation built from `[keyframe]` / `[frame]` / `[endkeyframe]`.
public struct KeyframeAnimationRequest: Equatable {
    public var id: Int
    public var nodes: [StageNodeID]
    public var frames: [KeyframeFrame]
    public var duration: Double
    /// `0` means infinite.
    public var count: Int
    public var delay: Double
    public var direction: String
    public var easing: String

    public init(id: Int, nodes: [StageNodeID], frames: [KeyframeFrame], duration: Double, count: Int,
                delay: Double, direction: String, easing: String) {
        self.id = id
        self.nodes = nodes
        self.frames = frames
        self.duration = duration
        self.count = count
        self.delay = delay
        self.direction = direction
        self.easing = easing
    }
}

/// Visual events emitted by the VM. The renderer applies `KAGRuntimeVM.stage` and calls the
/// completion handler when timed effects end (immediately for untimed ones).
public enum StageEvent: Equatable {
    case rebuild
    case background(duration: Double, method: String)
    case layer(name: String, duration: Double)
    case message(index: Int)
    case messageText(index: Int)
    case typeText(index: Int, from: Int, to: Int, msPerChar: Double)
    case completeTyping
    case glyph(index: Int, visible: Bool)
    case fixLayer
    case freeLayer
    case layerModes(duration: Double)
    case transition(duration: Double, method: String)
    case messagesHidden(Bool)
    case animate(AnimationRequest)
    case keyframe(KeyframeAnimationRequest)
    case stopAnimations(nodes: [StageNodeID])
    case quake(duration: Double, hmax: Double, vmax: Double, count: Int)
    case tooltip(buttonID: String?)
    case mask(color: KAGColor?, image: ImageRef?, duration: Double)
    case unmask(duration: Double)
    case backgroundMovie(key: String?, loop: Bool, volume: Double)
    case preload(keys: [String])
}

public struct AudioRequest: Equatable {
    /// Resolved asset key (`bgm/theme.m4a`) and the script-visible storage (`theme.ogg`).
    public var key: String
    public var storage: String
    public var loop: Bool
    /// 0...1 effective volume (tag volume x `[bgmopt]` / `[seopt]` x Config default).
    public var volume: Double
    /// Fade-in milliseconds.
    public var fadeIn: Double
    public var buffer: String

    public init(key: String, storage: String, loop: Bool, volume: Double, fadeIn: Double, buffer: String) {
        self.key = key
        self.storage = storage
        self.loop = loop
        self.volume = volume
        self.fadeIn = fadeIn
        self.buffer = buffer
    }
}

/// Audio events. Completion handlers are called when the sound ends (used by `[wbgm]`,
/// `[wse]`); fire-and-forget otherwise.
public enum AudioCommand: Equatable {
    case playBGM(AudioRequest)
    case crossfadeBGM(AudioRequest, duration: Double)
    case stopBGM(fadeOut: Double)
    case pauseBGM
    case resumeBGM
    case playSE(AudioRequest)
    case stopSE(buffer: String?, fadeOut: Double)
    case setBGMVolume(Double, duration: Double)
    case setSEVolume(Double, buffer: String?, duration: Double)
    case waitBGM
    case waitSE(buffer: String)
}

public struct DialogRequest: Equatable {
    public var type: String
    public var title: String
    public var text: String
    public var okLabel: String
    public var cancelLabel: String
    public var style: DialogStyle

    public init(type: String, title: String, text: String, okLabel: String, cancelLabel: String, style: DialogStyle) {
        self.type = type
        self.title = title
        self.text = text
        self.okLabel = okLabel
        self.cancelLabel = cancelLabel
        self.style = style
    }
}

public struct MovieRequest: Equatable {
    public var key: String
    public var storage: String
    public var skippable: Bool
    public var volume: Double
    public var muted: Bool

    public init(key: String, storage: String, skippable: Bool, volume: Double, muted: Bool) {
        self.key = key
        self.storage = storage
        self.skippable = skippable
        self.volume = volume
        self.muted = muted
    }
}

/// Requests for native SwiftUI overlays.
public enum UIRequest: Equatable {
    case showSave
    case showLoad
    case showBacklog
    case showMenu
    case dialog(DialogRequest)
    case edit(EditState)
    case movie(MovieRequest)
    case alert(String)
    case backToTitle
    case close(ask: Bool)
    case quickSaveDone
    case openURL(String)
    case titleChanged(String)
}

public enum UIResponse: Equatable {
    case done
    case confirmed(Bool)
    case text(String)
}

public enum VMLogLevel: String {
    case debug
    case info
    case warning
    case error
}

/// What the VM is currently waiting for.
public enum WaitState: String, Codable {
    case none
    case click
    case text
    case timer
    case effect
    case animation
    case transition
    case audio
    case movie
    case dialog
    case plugin
}
