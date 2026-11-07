import Foundation

public struct CallFrame: Codable, Equatable {
    public var index: Int
    public var storage: String
    public var autoNext: String
}

public struct IfFrame: Codable, Equatable {
    public var bool: Bool
    public var deep: Int
}

/// Serialised macro call frame (the JavaScript `mp` object is stored as JSON).
public struct MacroFrameSnapshot: Codable, Equatable {
    public var index: Int
    public var storage: String
    public var paramsJSON: String
}

public struct MacroDefinition: Codable, Equatable {
    public var storage: String
    public var index: Int
}

public struct CharaPartDefinition: Codable, Equatable {
    public var storage: String
    public var zIndex: String
    public var visible: Bool
}

public struct CharaLayerDefinition: Codable, Equatable {
    public var defaultPartID: String
    public var currentPartID: String
    public var zIndex: String
    public var allowStorage: String?
    public var parts: [String: CharaPartDefinition]
}

public struct CharaDefinition: Codable, Equatable {
    public var name: String
    public var storage: String
    public var width: String
    public var height: String
    public var jname: String
    public var color: String
    public var reflect: Bool
    public var faces: [String: String]
    public var layers: [String: CharaLayerDefinition]
    /// Part names in declaration order (JS object insertion order for `_layer`).
    public var layerOrder: [String]
    public var isShown: Bool
}

public struct CharaConfig: Codable, Equatable {
    public var posMode: Bool = true
    public var effect: String = "swing"
    public var ptext: String = ""
    public var time: Double = 600
    public var memory: Bool = false
    public var anim: Bool = true
    public var posChangeTime: Double = 600
    public var talkFocus: String = "none"
    public var talkAnim: String = "none"
}

public struct KeyframeFrame: Codable, Equatable {
    public var percent: Double
    public var properties: [String: String]
}

public struct AudioState: Codable, Equatable {
    public var currentBGM: String = ""
    public var currentBGMVolume: String = ""
    public var currentBGMLoop: Bool = true
    /// Looping sound effects per buffer (`buf` -> storage).
    public var loopingSE: [String: String] = [:]
    /// `[bgmopt]` / `[seopt]` master volumes (0...100).
    public var bgmVolume: Double = 100
    public var seVolume: Double = 100
    public var playBGM: Bool = true
    public var playSE: Bool = true
}

public struct DialogStyle: Codable, Equatable {
    public var graphic: String = ""
    public var okImage: String = ""
    public var cancelImage: String = ""
    public var titleColor: String = ""
    public var textColor: String = ""
    public var buttonColor: String = ""
    public var titleShadow: String = ""
    public var buttonShadow: String = ""
}

/// Everything needed to resume a game exactly where it was (`stat` + layers in Tyrano).
public struct RuntimeState: Codable, Equatable {
    public var scenario: String
    public var index: Int
    /// `yes` (continue with the next tag), `no` (wait for a click) or `stop` (`[s]`).
    public var resumeMode: String
    public var callStack: [CallFrame]
    public var ifStack: [IfFrame]
    public var macroStack: [MacroFrameSnapshot]
    public var macros: [String: MacroDefinition]
    public var fJSON: String
    public var mpJSON: String
    public var fontJSON: String
    public var defaultFontJSON: String
    public var charas: [String: CharaDefinition]
    public var jcharas: [String: String]
    public var charaConfig: CharaConfig
    public var keyframes: [String: [KeyframeFrame]]
    public var chSpeed: String
    public var isNowait: Bool
    public var logWrite: Bool
    public var title: String
    public var currentSaveStr: String
    public var currentMessageStr: String
    public var audio: AudioState
    public var dialogStyle: DialogStyle
    public var locateX: Double
    public var locateY: Double
    public var keyConfigEnabled: Bool
    public var translationActive: Bool
    public var stage: StageState
    /// `stat.flag_ref_page`: the next instruction clears the message layer (`[p]`).
    public var flagRefPage: Bool = false
}

public struct GameSnapshot: Codable, Equatable {
    public var version: Int
    public var title: String
    public var date: Date
    public var runtime: RuntimeState

    public init(title: String, date: Date = Date(), runtime: RuntimeState) {
        version = 1
        self.title = title
        self.date = date
        self.runtime = runtime
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> GameSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(GameSnapshot.self, from: data)
    }
}
