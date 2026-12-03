// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Reads Antigravity conversation transcripts under
/// `~/.gemini/antigravity/brain/<session>/.system_generated/logs/transcript.jsonl`.
/// Only step metadata, turn boundaries, model names and token counters are decoded;
/// prompts, replies, thinking text and tool outputs are ignored.
struct AntigravityReader: AgentHarnessReader {
    var provider: AgentProvider { .antigravity }

    func parse(_ line: Data, state: inout AgentLogState, now: Date) -> [AgentLogEntry] {
        guard let envelope = AgentLogObject(line), let type = envelope.string("type", maxBytes: 64) else { return [] }
        let date = AgentLogParser.timestamp(envelope.value("created_at")) ?? now

        switch type {
        case "USER_INPUT":
            var entries: [AgentLogEntry] = []
            if state.turnOpen {
                entries.append(.turnEnded(date, completed: false, duration: nil))
            }
            state.turnOpen = true
            entries.append(.turnBegan(date))
            entries.append(.turnContext(model: state.model, project: state.project))
            return entries

        case "SYSTEM_MESSAGE":
            if state.turnOpen {
                return [.turnActive(date)]
            }
            state.turnOpen = true
            return [.turnBegan(date), .turnContext(model: state.model, project: state.project)]

        case "GENERIC":
            return state.turnOpen ? [.turnActive(date)] : []

        case "PLANNER_RESPONSE":
            let model = envelope.string("model", maxBytes: 256)
                .flatMap { $0.isEmpty ? nil : AgentLogParser.native($0) } ?? ""
            if !model.isEmpty { state.model = model }

            let activeModel = model.isEmpty ? state.model : model
            let hasToolCalls = envelope.hasItems("tool_calls")
            let isRunning = envelope.string("status", maxBytes: 32) == "RUNNING"
            let continuesTurn = hasToolCalls || isRunning

            var entries: [AgentLogEntry] = []
            if continuesTurn {
                entries.append(state.turnOpen ? .turnActive(date) : .turnBegan(date))
                state.turnOpen = true
                entries.append(.turnContext(model: state.model, project: state.project))
            } else if state.turnOpen {
                entries.append(.turnContext(model: state.model, project: state.project))
            }

            if let usage = responseUsage(envelope, state: state, date: date, model: activeModel) {
                entries.append(usage)
            }

            if !continuesTurn && state.turnOpen {
                state.turnOpen = false
                entries.append(.turnEnded(date, completed: true, duration: nil))
            }
            return entries

        default:
            return []
        }
    }

    private func responseUsage(_ envelope: AgentLogObject, state: AgentLogState, date: Date,
                               model: String) -> AgentLogEntry? {
        func count(_ field: String) -> Int {
            min(envelope.unsignedInteger(field) ?? 0, 1_000_000_000_000)
        }
        let output = count("output_tokens")
        let reasoning = min(envelope.unsignedInteger("thinking_tokens")
                            ?? envelope.unsignedInteger("reasoning_tokens") ?? 0, output)
        let tokens = AgentTokens(input: count("input_tokens"),
                                 cacheWrite: count("cache_write_tokens"),
                                 cacheRead: count("cache_read_tokens"),
                                 output: output,
                                 reasoning: reasoning)
        guard tokens.total > 0 else { return nil }
        let step = envelope.unsignedInteger("step_index").map(String.init)
            ?? String(date.timeIntervalSince1970)
        let key = "antigravity:\(state.session):\(step)"
        let billable = AgentBillable(tokens: tokens)
        let priced = AgentPricing.cost(billable, model: model, at: date)
        let record = AgentUsageRecord(provider: .antigravity, date: date, model: model,
                                      project: state.project, session: state.session,
                                      tokens: tokens, cost: priced.cost, savings: priced.savings)
        return .usage(key: key, record: record, billable: billable)
    }

    /// Session id taken from `<root>/<session>/.system_generated/logs/transcript.jsonl`.
    static func adopt(path: String, into state: inout AgentLogState) {
        guard state.session.isEmpty else { return }
        let file = URL(fileURLWithPath: path, isDirectory: false)
        let logs = file.deletingLastPathComponent()
        let generated = logs.deletingLastPathComponent()
        let session = generated.deletingLastPathComponent().lastPathComponent
        if logs.lastPathComponent == "logs", generated.lastPathComponent == ".system_generated",
           !session.isEmpty, session != "/" {
            state.session = AgentLogParser.native(session)
        }
    }
}
