// PM2 runs both parts of Server Monitor:
//
//   pm2 start deploy/ecosystem.config.cjs     first start
//   pm2 restart deploy/ecosystem.config.cjs   after a code change (rebuild the frontend first)
//   pm2 save                                   remember them for the next boot
//
// Both listen on 127.0.0.1 only; Nginx is the way in from outside.
const path = require("path");

const root = path.join(__dirname, "..");

module.exports = {
  apps: [
    {
      name: "server-monitor-api",
      cwd: path.join(root, "backend"),
      script: ".venv/bin/uvicorn",
      args: "main:app --host 127.0.0.1 --port 8010",
      interpreter: "none",
      autorestart: true,
    },
    {
      name: "server-monitor-web",
      cwd: path.join(root, "frontend"),
      script: "node_modules/next/dist/bin/next",
      args: "start -p 3006 -H 127.0.0.1",
      env: { NODE_ENV: "production" },
      autorestart: true,
    },
  ],
};
