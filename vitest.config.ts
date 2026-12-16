// 后端测试发现范围：只跑 tests/（此前无配置用默认全仓扫描——uni 端加了 vitest 测试后，
// 根目录 vitest 也会捞到 frontend-uni/src/utils/__tests__，且解析不了 uni 的
// extends @vue/tsconfig，CI 全红。小程序测试由 frontend-uni/package.json 自己跑）
import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    include: ['tests/**/*.test.ts'],
  },
});
