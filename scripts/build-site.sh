#!/bin/sh
# Puts the static files of the web version in site/: the emulator, the official arm64 `puy`
# (compressed) and the licenses of all of it.
set -eu
cd "$(dirname "$0")/.."
scripts/fetch-puy.sh
scripts/fetch-notices.sh web
puy build --target web --compress

rm -rf site
mkdir -p site/emulator site/licenses
cp web/index.html web/style.css web/app.js web/worker.js site/
cp dist/web/puy-arm/puy.js dist/web/puy-arm/*.wasm dist/web/puy-arm/puy-arm.puyc site/emulator/
puy run tools/pack.pas build/puy-arm64/puy site/puy.zst

cp LICENSE site/licenses/puy-arm.txt
cp licenses/puy-libraries.txt site/licenses/puy-libraries.txt
for file in LICENSE NOTICE THIRD-PARTY-NOTICES; do
    cp "build/notices/web/$file" "site/licenses/puy-runtime-web-$file.txt"
    cp "build/puy-arm64/$file" "site/licenses/puy-linux-arm64-$file.txt"
done
python3 - <<'P' > site/site.json
import json, tomllib
package = tomllib.load(open('puy.toml', 'rb'))['package']
def puy(name, prefix):
    return {
        'name': name, 'version': package['toolchain'], 'license': 'MIT と、含まれるもののライセンス',
        'url': f"https://github.com/puy-lang/puy/releases/tag/v{package['toolchain']}",
        'texts': [{'title': f, 'path': f'licenses/{prefix}-{f}.txt'} for f in ('LICENSE', 'NOTICE', 'THIRD-PARTY-NOTICES')]
            + [{'title': 'C と Rust の標準ライブラリ', 'path': 'licenses/puy-libraries.txt'}]}
json.dump([
    {'name': 'puy-arm', 'version': package['version'], 'license': package['license'],
     'url': 'https://github.com/tokibito/puy-arm', 'texts': [{'title': 'LICENSE', 'path': 'licenses/puy-arm.txt'}]},
    puy('Puy(エミュレーターの実行環境)', 'puy-runtime-web'),
    puy('Puy(中で動く arm64 Linux 版)', 'puy-linux-arm64'),
], open('/dev/stdout', 'w'), ensure_ascii=False, indent=1)
P
# Every text must be there
python3 -c "
import json, os
for part in json.load(open('site/site.json')):
    for text in part['texts']:
        assert os.path.getsize('site/' + text['path']) > 0"
touch site/.nojekyll
ls -l site site/emulator
