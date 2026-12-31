import SwiftUI
struct BrandMark: View {
    let name: String
    let fallback: String
    var size: CGFloat = 38
    private var asset: String? {
        let n = name.lowercased()
        if n == "hermes" { return "hermes" }
        if n.contains("openhuman") { return "openhuman" }
        if n.contains("openclaw") { return "openclaw-color" }
        if n.contains("deepseek") { return "deepseek-color" }
        if n.contains("qwen") { return "qwen-color" }
        if n.contains("grok") { return "grok" }
        if n.contains("claude") { return "claude-color" }
        if n.contains("gemini") { return "gemini-color" }
        if n.contains("kimi") { return "kimi-color" }
        if n.contains("manus") { return "manus" }
        if n == "muse" || n.hasPrefix("meta-llama/") { return "metaai-color" }
        if n == "dots" || n.hasPrefix("gpt") || n.contains("openai/") { return "openai" }
        if n == "hugging face" { return "huggingface-color" }
        return nil
    }
    var body: some View {
        Group {
            if let asset {
                Image("brand-" + asset).resizable().scaledToFit()
            } else {
                Image(systemName: fallback).font(.system(size: size * 0.64, weight: .regular)).foregroundStyle(.secondary)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}
