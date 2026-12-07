import AgentBarCore

/// Every collector, in upstream's manifest order.
public enum Registry {
    public static let all: [any Collector] = [
        ClaudeCollector(),
        CodexCollector(),
        GrokCollector(),
        KimiCollector(),
        CursorCollector(),
        GrokBotCollector(),
        CopilotCollector(),
        MuseCollector(),
        AgyCollector(),
        DevinCollector(),
        OpenCodeCollector(),
        ZaiCollector(),
        OllamaCollector(),
        MiniMaxCollector(),
        OpenRouterCollector(),
        SyntheticCollector(),
    ]
}
