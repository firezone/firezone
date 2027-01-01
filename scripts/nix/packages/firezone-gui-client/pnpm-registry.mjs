// Serves a pnpm-registry.nix directory on a random loopback port and writes
// the port to the given file once it listens.
import { createServer } from "node:http";
import { createReadStream, writeFileSync } from "node:fs";
import { join, normalize } from "node:path";

const [root, portFile] = process.argv.slice(2);

const server = createServer((req, res) => {
  const path = normalize(
    decodeURIComponent(new URL(req.url, "http://localhost").pathname)
  );
  createReadStream(join(root, path))
    .on("error", () => res.writeHead(404).end())
    .on("open", () =>
      res.writeHead(200, { "content-type": "application/octet-stream" })
    )
    .pipe(res);
});

server.listen(0, "127.0.0.1", () => {
  writeFileSync(portFile, String(server.address().port));
});
