// Prints its address once it listens. /cut-off closes the connection part way through the body. Its headers overfill a pipe, so a reader that stops at the first one breaks the writer.
import { createServer } from 'node:http';
import { stdout } from 'node:process';

const PADDING_HEADER_COUNT = 100;
const PADDING_HEADER_BYTES = 2000;
const CUT_OFF_PATH = '/cut-off';

const paddingHeaders = Array.from(
  { length: PADDING_HEADER_COUNT },
  (_unused, index) => [`X-Padding-${index}`, 'x'.repeat(PADDING_HEADER_BYTES)],
);

const site = createServer((request, response) => {
  if (request.url === CUT_OFF_PATH) {
    response.writeHead(200, [
      'Cache-Control',
      'no-cache',
      'Content-Length',
      '100',
    ]);
    response.write('part of the body', () => response.destroy());
    return;
  }
  response.writeHead(
    200,
    [
      ['Cache-Control', 'no-cache'],
      ...paddingHeaders,
      ['Strict-Transport-Security', 'max-age=31536000'],
    ].flat(),
  );
  response.end('ok');
});

site.listen(0, '127.0.0.1', () => {
  stdout.write(`http://127.0.0.1:${site.address().port}/\n`);
});
