import { test } from "./fixtures/browser.fixture";
import { LoginPage } from "./pages/login.page";
import { CouponPage } from "./pages/coupon.page";
import { TelegramService } from "./services/telegram.service";
import { runActivation } from "./services/activation.service";

// Activations per process. After this many the browser is closed and the launcher restarts the process.
const BATCH_LIMIT = 100;

test("activate PayBack coupons", async ({ page }) => {
  const userEmailOrId = process.env.userEmailOrId as string;
  const userPassword = process.env.userPassword as string;
  const telegram = new TelegramService();
  const couponPage = new CouponPage(page);
  const requestManualTurnstile = () =>
    telegram.send(
      "*PAYBACK Coupons*\nCloudflare Turnstile — bitte Checkbox im Browser manuell lösen (Fenster öffnen).",
    );
  // The cron wrapper sets UNATTENDED: its browser runs on an invisible Xvfb display, and the wrapper retries by itself.
  const loginPage = new LoginPage(page, process.env.UNATTENDED ? undefined : requestManualTurnstile);

  await runActivation({
    login: async () => {
      await loginPage.navigate();
      await loginPage.dismissCookieConsent();
      await loginPage.login(userEmailOrId, userPassword);
    },
    couponPage,
    batchLimit: BATCH_LIMIT,
  });
});
