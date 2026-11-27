import { createRelay } from './server.mjs';
const port = Number(process.env.PYGG_SYNC_PORT ?? 8787);
if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid port');
const server = createRelay({token:process.env.PYGG_SYNC_DEV_TOKEN});
server.listen(port,'127.0.0.1',()=>console.log('Pygg Sync DEV relay http://127.0.0.1:'+port));
for (const signal of ['SIGINT','SIGTERM']) process.once(signal,()=>server.close(()=>process.exit(0)));
