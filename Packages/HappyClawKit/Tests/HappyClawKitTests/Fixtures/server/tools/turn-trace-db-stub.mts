// Stand-in for the server's src/db.ts when running generate-turn-trace.mts: only what src/turn-trace.ts
// imports. upsertTurnTrace/getTurnTrace keep the same columns as the real ones, in memory.
export interface TurnTraceRecord {
  chat_jid: string; turn_id: string; thinking: string; thinking_duration_ms: number | null;
  trace_json: string; steps_json: string; steps_dropped: number; created_at: string;
}
const rows = new Map<string, TurnTraceRecord>();
export function upsertTurnTrace(input: { chatJid: string; turnId: string; thinking: string; thinkingDurationMs?: number | null; traceJson: string; stepsJson?: string; stepsDropped?: number; createdAt?: string; }): void {
  rows.set(`${input.chatJid}\0${input.turnId}`, {
    chat_jid: input.chatJid, turn_id: input.turnId, thinking: input.thinking,
    thinking_duration_ms: input.thinkingDurationMs ?? null, trace_json: input.traceJson,
    steps_json: input.stepsJson ?? '[]', steps_dropped: input.stepsDropped ?? 0,
    created_at: input.createdAt ?? new Date().toISOString(),
  });
}
export function getTurnTrace(chatJid: string, turnId: string) { return rows.get(`${chatJid}\0${turnId}`); }
export const getLastAgentMessageIdsForTurns = () => new Map();
export const getWorkspaceInteractionMode = () => 'assistant';
export const getWorkspaceProcessVisibility = () => 'full';
export const listTurnIdsWithProgress = () => new Set();
export const listTurnIdsWithTrace = () => new Set();
