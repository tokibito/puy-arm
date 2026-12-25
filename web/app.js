// The page of puy-arm. Each run has a Worker of its own (worker.js), so it can be stopped.

const $ = (id) => document.getElementById(id);

const samples = {
  Hello: "program H; begin WriteLn('Hello'); end.\n",
  "計算と文字列": `program Primes;

function IsPrime(N: Integer): Boolean;
begin
  var D := 2;
  while D * D <= N do
  begin
    if N mod D = 0 then
      Exit(False);
    Inc(D);
  end;
  Result := N > 1;
end;

begin
  var Line := '';
  var Count := 0;
  for var I := 1 to 60 do
    if IsPrime(I) then
    begin
      Line := Line + '*';
      Inc(Count);
      WriteLn(Line, ' ', I);
    end;
  WriteLn(Count, ' primes');
end.
`,
  "コンパイルエラー": "program Broken;\nbegin\n  WriteLn(Missing);\nend.\n",
};

for (const { name, version, license, url, texts } of await (await fetch("site.json")).json()) {
  const item = document.createElement("li");
  const link = document.createElement("a");
  link.href = url;
  link.textContent = `${name} ${version}`.trim();
  item.append(link, ` (${license}): `);
  texts.forEach(({ title, path }, i) => {
    const text = document.createElement("a");
    text.href = path;
    text.textContent = title;
    item.append(i ? "、" : "", text);
  });
  $("versions").append(item);
}

for (const name of Object.keys(samples)) $("sample").add(new Option(name));
const showSample = () => ($("source").value = samples[$("sample").value]);
$("sample").addEventListener("change", showSample);
showSample();

let worker = null;
let timer = 0;
let statistics = "";

function finish(message) {
  worker?.terminate();
  worker = null;
  clearInterval(timer);
  $("run").disabled = false;
  $("stop").disabled = true;
  $("status").textContent = message;
}

function show(text, isError) {
  const part = document.createElement("span");
  if (isError) part.className = "error";
  part.textContent = text;
  $("output").append(part);
}

$("run").addEventListener("click", () => {
  $("output").replaceChildren();
  $("run").disabled = true;
  $("stop").disabled = false;
  statistics = "";
  const startedAt = performance.now();
  const tick = () => {
    $("status").textContent = `動いています… ${Math.floor((performance.now() - startedAt) / 1000)} 秒`;
  };
  tick();
  timer = setInterval(tick, 1000);
  worker = new Worker("worker.js", { type: "module" });
  worker.onmessage = ({ data }) => {
    if (data.output !== undefined) {
      show(data.output, false);
    } else if (data.error !== undefined) {
      // The last line of the emulator tells how much it did
      const match = data.error.match(/puy-arm: (\d+) instructions, (\d+) ms.*\n/);
      if (match) {
        statistics = `、${Number(match[1]).toLocaleString("ja")} 命令、${(match[2] / 1000).toFixed(1)} 秒`;
        data.error = data.error.replace(match[0], "");
      }
      if (data.error) show(data.error, true);
    } else if (data.failure !== undefined) {
      finish(`動かせませんでした: ${data.failure}`);
    } else {
      finish(`終わりました(終了コード ${data.exitCode}${statistics})`);
    }
  };
  worker.onerror = (e) => finish(`動かせませんでした: ${e.message}`);
  worker.postMessage({ source: $("source").value });
});
$("stop").addEventListener("click", () => finish("止めました"));

// Only now does the button do something
$("run").disabled = false;
$("status").textContent = "「実行」を押すと、約 10 MB を読み込んで始めます。";
