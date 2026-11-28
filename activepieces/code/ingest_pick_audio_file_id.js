// Gym - Ingest, step_2 "Pick audio file id"
// Input: message = {{trigger['output'].message}}
export const code = async (inputs) => {
  const m = inputs.message || {};
  const a = m.voice || m.audio || {};
  return { file_id: a.file_id || null, mime_type: a.mime_type || null };
};
