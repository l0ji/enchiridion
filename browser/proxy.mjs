import { lookup } from 'node:dns/promises';
import { createServer } from 'node:http';
import { BlockList, connect, isIPv4 } from 'node:net';
import { once } from 'node:events';

const denied = new BlockList();
for (const range of [
  '0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8',
  '168.63.129.16/32', '169.254.0.0/16', '172.16.0.0/12', '192.0.0.0/24',
  '192.0.2.0/24', '192.88.99.0/24', '192.168.0.0/16', '198.18.0.0/15',
  '198.51.100.0/24', '203.0.113.0/24', '224.0.0.0/4', '240.0.0.0/4',
]) {
  const [address, bits] = range.split('/');
  denied.addSubnet(address, Number(bits));
}

export async function destination(authority, resolve = lookup) {
  const match = /^([a-zA-Z0-9.-]{1,253}):443$/.exec(authority);
  if (!match) throw new Error('Expected an HTTPS destination');
  const { address } = await resolve(match[1], { family: 4 });
  if (!isIPv4(address) || denied.check(address)) throw new Error('Non-public address');
  return address;
}

export async function startProxy() {
  const sockets = new Set();
  const server = createServer((_, response) => response.writeHead(403).end());
  server.maxConnections = 128;
  server.on('connection', socket => {
    sockets.add(socket);
    socket.once('close', () => sockets.delete(socket));
    socket.setTimeout(30000, () => socket.destroy());
  });
  server.on('connect', async (request, client, head) => {
    client.on('error', () => client.destroy());
    try {
      // Connect to the checked address, never a second DNS lookup
      const host = await destination(request.url);
      if (client.destroyed) return;
      const remote = connect({ host, port: 443 });
      client.once('close', () => remote.destroy());
      remote.once('close', () => client.destroy());
      remote.on('error', () => remote.destroy());
      remote.setTimeout(30000, () => remote.destroy());
      remote.once('connect', () => {
        client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
        if (head.length) remote.write(head);
        client.pipe(remote).pipe(client);
      });
    } catch {
      client.destroy();
    }
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    close() {
      server.close();
      for (const socket of sockets) socket.destroy();
    },
  };
}
