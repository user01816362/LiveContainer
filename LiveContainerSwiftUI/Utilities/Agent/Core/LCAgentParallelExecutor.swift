//
//  LCAgentParallelExecutor.swift
//  LiveContainerSwiftUI
//
//  Partitions an assistant turn's tool calls into contiguous runs:
//  - Contiguous `.parallelReadOnly` runs execute concurrently via `withTaskGroup`
//    and merge results back in exact original call order.
//  - `.serialMutating` and `.interactive` calls execute strictly sequentially,
//    honoring Task cancellation and `ask_user` early exit.
//

import Foundation

enum LCAgentToolExecutionRun: Sendable {
    case parallelReadOnly([(index: Int, call: LCAgentToolCall)])
    case serial(index: Int, call: LCAgentToolCall)
}

enum LCAgentParallelExecutor {
    /// Partitions `toolCalls` into contiguous runs preserving exact call order.
    static func partition(_ toolCalls: [LCAgentToolCall]) -> [LCAgentToolExecutionRun] {
        var runs: [LCAgentToolExecutionRun] = []
        var currentParallel: [(index: Int, call: LCAgentToolCall)] = []

        func flushParallel() {
            guard !currentParallel.isEmpty else { return }
            if currentParallel.count == 1 {
                let single = currentParallel[0]
                runs.append(.serial(index: single.index, call: single.call))
            } else {
                runs.append(.parallelReadOnly(currentParallel))
            }
            currentParallel.removeAll(keepingCapacity: true)
        }

        for (idx, call) in toolCalls.enumerated() {
            let mode = LCAgentToolMetadata.executionMode(for: call)
            if mode == .parallelReadOnly {
                currentParallel.append((index: idx, call: call))
            } else {
                flushParallel()
                runs.append(.serial(index: idx, call: call))
            }
        }
        flushParallel()
        return runs
    }

    /// Executes a contiguous batch of read-only tool calls concurrently and returns
    /// their outcomes merged in exact original `index` order.
    static func executeParallelRun(
        _ entries: [(index: Int, call: LCAgentToolCall)],
        executor: @escaping @Sendable (LCAgentToolCall) async -> LCAgentToolExecutionOutcome
    ) async -> [(index: Int, call: LCAgentToolCall, outcome: LCAgentToolExecutionOutcome)] {
        guard !entries.isEmpty else { return [] }
        guard entries.count > 1 else {
            let only = entries[0]
            let outcome = await executor(only.call)
            return [(index: only.index, call: only.call, outcome: outcome)]
        }

        let callByIndex: [Int: LCAgentToolCall] = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.index, $0.call) }
        )

        let outcomesByIndex: [Int: LCAgentToolExecutionOutcome] = await withTaskGroup(
            of: (Int, LCAgentToolExecutionOutcome).self,
            returning: [Int: LCAgentToolExecutionOutcome].self
        ) { group in
            for entry in entries {
                let callIndex = entry.index
                let call = entry.call
                group.addTask {
                    if Task.isCancelled {
                        return (
                            callIndex,
                            LCAgentToolExecutionOutcome(
                                content: "Tool execution cancelled.",
                                isError: true
                            )
                        )
                    }
                    let outcome = await executor(call)
                    return (callIndex, outcome)
                }
            }

            var collected: [Int: LCAgentToolExecutionOutcome] = [:]
            collected.reserveCapacity(entries.count)
            for await (idx, outcome) in group {
                collected[idx] = outcome
            }
            return collected
        }

        return entries.compactMap { entry in
            guard let call = callByIndex[entry.index],
                  let outcome = outcomesByIndex[entry.index] else {
                return nil
            }
            return (index: entry.index, call: call, outcome: outcome)
        }
    }
}
