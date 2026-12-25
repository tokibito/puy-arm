// Opens the page (site/, from scripts/build-site.sh) in a headless Chromium, served as plain files
// under /puy-arm/, and runs programs: node tests/web/run.mjs

import { close, page, problems, url } from "./browser.mjs";

const check = (ok, what) => {
  if (!ok) throw new Error(what);
};
const run = async () => {
  await page.click("#run");
  await page.waitForFunction(() => !document.getElementById("run").disabled, null, { timeout: 60000 });
  return { output: await page.innerText("#output"), status: await page.innerText("#status") };
};

try {
  // The button waits for the page to be ready, however slow a file is
  await page.route("**/site.json", async (route) => {
    await new Promise((resolve) => setTimeout(resolve, 500));
    await route.continue();
  });
  await page.goto(url);
  check(await page.isDisabled("#run"), "the button works before the page is ready");
  const hello = await run();
  check(hello.output.trim() === "Hello" && hello.status.includes("終了コード 0"), JSON.stringify(hello));
  console.log(hello.status);

  await page.selectOption("#sample", "計算と文字列");
  const primes = await run();
  check(primes.output.includes("17 primes") && primes.status.includes("終了コード 0"), JSON.stringify(primes));
  console.log(primes.status);

  await page.selectOption("#sample", "コンパイルエラー");
  const broken = await run();
  check(broken.output.includes("Missing") && broken.status.includes("終了コード 1"), JSON.stringify(broken));

  await page.fill("#source", "program Endless; begin while True do; end.");
  await page.click("#run");
  await page.waitForTimeout(2000);
  check(await page.isEnabled("#stop"), `it ended: ${await page.innerText("#output")}`);
  await page.click("#stop");
  check((await page.innerText("#status")) === "止めました", "the run did not stop");

  const links = await page.$$eval("#versions a", (all) => all.map((a) => a.href));
  const texts = links.filter((link) => link.startsWith(url));
  check(texts.length === 9, `${texts.length} license texts`);
  for (const link of texts) {
    const size = await page.evaluate(async (l) => (await (await fetch(l)).text()).length, link);
    check(size > 500, `${link} is empty`);
  }
  check(problems.length === 0, problems.join("; "));
  if (process.env.SCREENSHOT) {
    await page.selectOption("#sample", "計算と文字列");
    await run();
    await page.screenshot({ path: process.env.SCREENSHOT, fullPage: true });
    await page.setViewportSize({ width: 390, height: 844 });
    await page.screenshot({ path: process.env.SCREENSHOT.replace(".png", "-phone.png"), fullPage: true });
  }
  console.log("ok");
} catch (e) {
  console.error(e.message);
  process.exitCode = 1;
} finally {
  await close();
}
