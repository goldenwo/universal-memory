// server/test/helpers/fake-embedding-apis.mjs — the embedding endpoints of the paid providers, as
// answers for useFakeNetwork's `hosts`. They give each model the vector size the live API gives it.

export const GOOGLE = 'https://generativelanguage.googleapis.com';

// What the live APIs return when a request names no size (the providers' documentation, not the
// pricing table: the boot tests hold the table to this).
export const NATIVE_SIZE = {
  'text-embedding-3-small': 1536,
  'text-embedding-3-large': 3072,
  'gemini-embedding-2': 3072,
  'text-embedding-004': 768,
};

const vectorFor = (model, asked) => {
  const native = NATIVE_SIZE[model];
  if (!native) return { error: `The model \`${model}\` does not exist` };
  if (asked > native) return { error: `Invalid value for 'dimensions' = ${asked}. Must be less than or equal to ${native}` };
  return { vector: new Array(asked ?? native).fill(0.5) };
};

export function answerOpenAI(pathname, { model, dimensions, encoding_format: format }) {
  const { error, vector } = vectorFor(model, dimensions);
  if (error) return Response.json({ error: { message: error, type: 'invalid_request_error' } }, { status: 400 });
  const embedding = format === 'base64' ? Buffer.from(Float32Array.from(vector).buffer).toString('base64') : vector;
  return Response.json({ object: 'list', model, data: [{ object: 'embedding', index: 0, embedding }], usage: { prompt_tokens: 1, total_tokens: 1 } });
}

export function answerGoogle(pathname, body) {
  const [, model] = pathname.match(/models\/([^:]+):batchEmbedContents$/) ?? [];
  const { error, vector } = vectorFor(model, body.requests[0].outputDimensionality);
  return error
    ? Response.json({ error: { code: 400, message: error } }, { status: 400 })
    : Response.json({ embeddings: [{ values: vector }] });
}
