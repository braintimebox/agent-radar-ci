import SwiftUI
struct BrandMark: View {
    let name: String
    let fallback: String
    var size: CGFloat = 38
    static let assets: [String: String] = [
        "claude duet": "claude-color",
        "dots": "openai",
        "grok bot": "grok",
        "kimi ai agent": "kimi-color",
        "gemini spark": "gemini-color",
        "muse": "metaai-color",
        "hermes": "hermes",
        "manus cue": "manus",
        "openclaw": "openclaw-color",
        "qwen go": "qwen-color",
        "opencode": "opencode",
        "deepseek harness": "deepseek-color",
        "codex": "codex",
        "gpt-6.3 astra": "openai",
        "gpt-6.1 terra": "openai",
        "deepseek v4.1 flash": "deepseek-color",
        "claude haiku 5.5": "claude-color",
        "gpt-6 luna": "openai",
        "openhuman": "openhuman",
        "hugging face": "huggingface-color",
    ]
    static let symbols: [String: (String, Color)] = [
        "nubobot": ("cloud.fill", .cyan),
        "openbot": ("antenna.radiowaves.left.and.right", .mint),
        "instinct": ("waveform.path.ecg", .orange),
        "town": ("building.2.fill", .blue),
        "fo": ("wind", .cyan),
        "hark pro": ("waveform", .pink),
        "poke": ("hand.point.up.left.fill", .yellow),
        "hey momo": ("face.smiling", .pink),
        "tomo": ("moon.stars.fill", .indigo),
        "openduet": ("music.note.list", .purple),
        "nanoclaw": ("pawprint.fill", .orange),
        "pally": ("person.2.fill", .teal),
        "mem0": ("infinity", .white),
        "nanobot": ("atom", .cyan),
        "mirix": ("brain.head.profile", .purple),
        "today": ("sun.max.fill", .yellow),
        "supermemory": ("brain", .mint),
        "leon": ("hare.fill", .orange),
        "open instinct": ("bolt.horizontal.fill", .mint),
        "openjarvis": ("scope", .blue),
        "openpoke": ("hand.tap.fill", .teal),
        "zeroclaw": ("circle.slash", .red),
        "openmanus": ("hand.raised.fill", .blue),
        "soduwork": ("briefcase.fill", .indigo),
    ]
    private var asset: String? {
        let n = name.lowercased()
        if let match = Self.assets[n] { return match }
        if n.hasPrefix("gemini ") { return "gemini-color" }
        if n.hasPrefix("claude ") { return "claude-color" }
        if n.hasPrefix("gpt-") { return "openai" }
        guard n.contains("/") else { return nil }
        let owners = ["openai":"openai", "meta-llama":"metaai-color", "deepseek-ai":"deepseek-color", "qwen":"qwen-color", "moonshotai":"kimi-color"]
        return owners[String(n.prefix { $0 != "/" })]
    }
    var body: some View {
        Group {
            if let asset {
                Image("brand-" + asset).resizable().scaledToFit()
            } else if let symbol = Self.symbols[name.lowercased()] {
                Image(systemName: symbol.0).resizable().scaledToFit()
                    .frame(width: size * 0.79, height: size * 0.79).foregroundStyle(symbol.1)
            } else {
                Image(systemName: fallback).font(.system(size: size * 0.64, weight: .regular)).foregroundStyle(.secondary)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct ProductLabel: View {
    let product: Product
    var body: some View {
        HStack(spacing: 10) {
            BrandMark(name: product.name, fallback: product.kind == .model ? "cpu" : "person.crop.circle", size: 32)
            Text(product.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
        }
    }
}
#if targetEnvironment(simulator)
struct MarkCheck: View {
    let names = (Array(BrandMark.assets.keys) + Array(BrandMark.symbols.keys)).sorted()
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 14) {
            ForEach(names, id: \.self) { name in
                VStack {
                    BrandMark(name: name, fallback: "questionmark")
                    Text(name).font(.system(size: 10)).lineLimit(1).minimumScaleFactor(0.55)
                }
            }
        }.padding(8)
    }
}
#endif
