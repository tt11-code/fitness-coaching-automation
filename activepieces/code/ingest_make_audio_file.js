// Gym - Ingest, step_4 "Make audio file"
// Inputs: base64 = {{step_3['output'].file_content_base64}}, mime_type = {{step_2['output'].mime_type}}
// Groq's file input needs a data URI, not bare base64.
export const code = async ({ base64, mime_type }) => ({
  file: base64.startsWith('data:') ? base64 : `data:${mime_type || 'audio/ogg'};base64,${base64}`,
});
