# distributed-tracing-docs

Documentation for Alauda Container Platform Distributed Tracing

## Documentation Dependencies

- Ensure that [Node.js](https://nodejs.org/en/) and [npm](https://www.npmjs.com/) are installed locally
- Use `yarn` to install dependencies

```bash
$ yarn install
```

- It's recommended to use [Visual Studio Code](https://code.visualstudio.com/) editor and install the [MDX](https://marketplace.visualstudio.com/items?itemName=unifiedjs.vscode-mdx) extension for document writing

## Documentation Quick Start

- `yarn dev`: Start the local development server, file modifications will update in real-time. (**Note:** Left navigation bar related modifications require restarting the service)
- `yarn build`: Build production environment code, static files will be generated in the `dist` directory after build completion
- `yarn serve`: Preview the built static files locally

## 插件版本更新

仅构建号变化时无需更新文档。安装步骤按 `stable` 频道核对完整 CSV，镜像引用从已安装的 `distributed-tracing-manifest` 获取。文档中的构建号示例统一用 `-r0`。

## Jaeger 版本更新

当 Jaeger 发布新版本时，可以使用 `hack/update-jaeger-version.sh` 更新相关 MDX 文档中的版本号。

### 更新 Jaeger 版本号

脚本接收旧版本和新版本两个参数，推荐使用不带 `v` 的 `x.y.z` 格式（同时兼容带 `v` 的格式）：

```bash
# 用法: ./hack/update-jaeger-version.sh <旧版本> <新版本>
./hack/update-jaeger-version.sh 2.23.0 2.24.0
```

脚本只更新 `docs/en/**/*.mdx` 中 Jaeger 上游仓库 `https://github.com/jaegertracing/jaeger` 的版本化目录和文件链接（`tree`、`blob`），保留历史版本说明。迁移指南由 `release-2.1` 分支维护。

### Jaeger 新版本内容同步更新

让 AI 读取当前版本到新版本更新的内容：https://github.com/jaegertracing/jaeger/releases。
然后分析当前文档是否有需要同步更新的部分，review 后执行更新。

### sites.yaml 更新

更新 [sites.yaml](./sites.yaml) 中的最新外链站点。
