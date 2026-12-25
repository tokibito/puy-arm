# puy-arm

Object Pascal([Puy](https://github.com/puy-lang/puy))だけで書いた、arm64 Linux のユーザーモードエミュレーター。
公式リリースの arm64 Linux 版 `puy` を、無改造で動かす。Linux カーネルは使わず、システムコールはエミュレーターが処理する。

```
$ cat hello.pas
program H; begin WriteLn('Hello'); end.
$ puy-arm puy run hello.pas
Hello
```

端末でも、ブラウザーでも動く。結果は [REPORT.md](REPORT.md) にまとめた。

## 使い方

Puy 0.3.0 が要る。

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.3.0/install.sh | PUY_VERSION=0.3.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build
scripts/fetch-puy.sh                               # arm64 版の puy を build/puy-arm64/ に取得
export PATH="$PWD/dist/linux-x64:$PWD/build/puy-arm64:$PATH"
puy-arm puy run tests/programs/hello.pas
puy-arm --stats puy run tests/programs/calc.pas    # 終わりに命令数と速度を表示
```

- 名前だけを渡すと、`PATH` から arm64 の実行ファイルを探す。同じ名前の、この計算機用のものは飛ばす
- 動かせるのは、静的リンクで固定アドレス(ET_EXEC)の実行ファイル
- 読み取りはこの計算機のファイルをそのまま使う。書き込みは、作業ディレクトリと `<一時ディレクトリ>/puy-arm-<uid>/` の
  下だけ。ゲストの `PUY_HOME` と `TMPDIR` もそこになる。信頼できないプログラムを閉じ込めるための仕組みではない
- 実装のない命令やシステムコールに当たると、場所と番号を表示して、終了コード 125 で止まる

## 仕組み

| 場所 | 内容 |
| --- | --- |
| `src/Arm/Cpu.pas` | レジスターと命令(整数、分岐、ロードとストア、浮動小数点、NEON) |
| `src/Arm/Loop.tmpl`、`Loop.weights` | 命令ループの元(操作の本体と、実行の頻度) |
| `tools/genloop.pas` | 命令ループの生成。`scripts/tune-loop.sh` で頻度を測り直す |
| `src/Arm/Memory.pas` | 4 GiB のアドレス空間。触れたページだけがメモリーを使う |
| `src/Arm/Elf.pas` | 実行ファイルの配置と、最初のスタック |
| `src/Arm/Process.pas` | スレッド、ファイル記述子、システムコール |
| `src/Arm/Files.pas` | この計算機のファイルと、ブラウザー用のメモリー上のファイル |
| `web/` | ページ。エミュレーターは Worker で動く |

## システムモード（作りかけ）

`puy-arm --kernel <image>` は、OS のないプログラムを EL1 で動かす。RAM は 0x40000000 から 128 MiB、イメージは
0x40080000 に置く。あるのは、EL0 と EL1、例外、ページテーブル、シリアルの出力、PSCI の電源オフだけで、割り込みと
タイマーはまだない。Linux は動かない。

| 場所 | 内容 |
| --- | --- |
| `src/Arm/Mmu.pas` | 物理メモリーとデバイス、アドレス変換、EL ごとの TLB |
| `src/Arm/System.pas` | システムレジスター、例外の出入り、特権命令 |
| `src/Arm/Machine.pas` | RAM、シリアル、ファームウェア |

## テスト

```
sudo apt-get install -y qemu-user-static qemu-system-arm gcc-aarch64-linux-gnu
scripts/build-tests.sh          # 比較に使うゲストのプログラムを作る
puy build && puy test           # qemu-aarch64-static と結果を比べる
scripts/build-site.sh           # site/ に静的ファイル一式を作る
node tests/web/run.mjs          # Playwright が要る。ブラウザーで操作する
```

qemu は比較の相手にだけ使う。命令のテストは、`tests/data/` にある形の命令をランダムに変形し、1 命令ごとの
レジスター、フラグ、メモリーを比べる。

## 公開する

最初の 1 回だけ、GitHub で次の設定をする。

1. Settings → Pages → Build and deployment の Source を「GitHub Actions」にする
2. Settings → Environments → `github-pages` → Deployment branches and tags に、タグの規則 `v*` を加える

公開するときは、`puy.toml` のバージョンを上げ、`v0.1.0` のようなタグでリリースを公開する。手でファイルを添付する必要は
ない。`.github/workflows/release.yml` がテストし、実行ファイルとサイトの zip をそのリリースに添付して、Pages にデプロイする。
サイトで動かす arm64 版の `puy` は、Puy の公式リリースから取得し、SHA-256 を確かめる。

大きいファイルは Releases だけに置く。Actions の artifact は、Pages が必要とするサイト一式(約 10 MB)だけで、
保持期間は 1 日、デプロイの後にすぐ消す。

`site/` は相対パスだけの静的ファイルなので、ほかの静的サーバーに置いても動く。

## ライセンス

puy-arm は MIT(`LICENSE`)。リポジトリに `puy` の実行ファイルは入れていない。配布物には次のものが入る。

| 配布物 | 入っているもの | 表示 |
| --- | --- | --- |
| 実行ファイルの zip | Puy の実行環境 | zip の `puy/` |
| サイト | Puy の実行環境(Web 用)と、公式リリースの arm64 Linux 版 `puy`(Zstandard で圧縮しただけのもの) | `licenses/`。ページからリンクする |

- Puy は MIT。含まれる第三者のものの表示は、同じ版の公式アーカイブの `NOTICE` と `THIRD-PARTY-NOTICES` を写す
- その表示に項目のない C の標準ライブラリ(musl)と Rust の標準ライブラリの分は、`licenses/puy-libraries.txt` に
  まとめ、一緒に入れる
- qemu と gcc はテストで使うだけで、配布しない

| 文書 | 内容 |
| --- | --- |
| [REPORT.md](REPORT.md) | 到達点、性能、Puy の評価 |
| [FRICTION.md](FRICTION.md) | Puy の不具合、不足、遅い箇所(再現コード付き) |
| [DECISIONS.md](DECISIONS.md) | 実装の判断 |
| [LATER.md](LATER.md) | やらなかったこと |
| [PROGRESS.md](PROGRESS.md) | 各段階の時刻 |
