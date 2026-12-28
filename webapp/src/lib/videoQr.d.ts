// Only the canvas renderer is used here. The package root also loads server-side timer and stream types.
declare module "qrcode/lib/browser.js" {
  const qr: { toCanvas(text: string, opts: { width: number }): Promise<HTMLCanvasElement> };
  export default qr;
}
