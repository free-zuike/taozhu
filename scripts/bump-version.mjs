// 发版版本号同步工具：一条命令改全端 5 处版本号（与 .github/workflows/build-all.yml 的
// 一致性门禁同款正则，改完自校验，不一致即失败）。
//   用法：
//     node scripts/bump-version.mjs              # 末位 +1（0.17.538 → 0.17.539）
//     node scripts/bump-version.mjs 0.18.0       # 指定三位版本号
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const files = [
  { path: 'src/version.ts', re: /(export const APP_VERSION = ')([\d.]+)(')/ },
  { path: 'frontend-flutter/lib/version.dart', re: /(const APP_VERSION = ')([\d.]+)(')/ },
  { path: 'frontend-flutter/pubspec.yaml', re: /^(version:\s*)(\S+)$/m },
  { path: 'frontend-uni/src/version.ts', re: /(export const APP_VERSION = ')([\d.]+)(')/ },
  { path: 'frontend-uni/src/manifest.json', re: /("versionName"\s*:\s*")([\d.]+)(")/ },
];

const arg = process.argv[2] ?? '';
let version = arg;
if (!version) {
  // 未指定 → 末位 +1（读服务端版本号为准）
  const cur = readFileSync(join(root, files[0].path), 'utf8').match(files[0].re)?.[2] ?? '';
  const parts = cur.split('.');
  if (parts.length !== 3 || parts.some((x) => !/^\d+$/.test(x))) {
    console.error(`当前版本号「${cur}」不是三位数字，请显式指定：node scripts/bump-version.mjs 0.18.0`);
    process.exit(1);
  }
  parts[2] = String(Number(parts[2]) + 1);
  version = parts.join('.');
}
if (!/^\d+\.\d+\.\d+$/.test(version)) {
  console.error(`版本号必须三位（主.功能.修复），收到「${version}」（微信小程序不支持四段）`);
  process.exit(1);
}

for (const f of files) {
  const full = join(root, f.path);
  const text = readFileSync(full, 'utf8');
  const m = text.match(f.re);
  if (!m) {
    console.error(`✗ ${f.path} 未匹配到版本号（正则失效，文件格式变了？）`);
    process.exit(1);
  }
  // 组数不定（pubspec 只有前缀组，其余首尾两组）：按实际匹配组数拼模板，避免 $3 字面量
  const rep = m.length >= 4 ? `$1${version}$3` : `$1${version}`;
  writeFileSync(full, text.replace(f.re, rep));
  // 自校验：改完重读，必须恰好等于目标（与 CI 门禁同一口径）
  const got = readFileSync(full, 'utf8').match(f.re)?.[2] ?? '';
  if (got !== version) {
    console.error(`✗ ${f.path} 改写后为「${got}」，与「${version}」不一致`);
    process.exit(1);
  }
  console.log(`✓ ${f.path}: ${m[2]} → ${version}`);
}
console.log(`\n全端版本已同步到 v${version}（服务端/Flutter/uni 代码+manifest，共 5 处）`);
