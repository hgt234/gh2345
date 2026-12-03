const pptxgen = require("pptxgenjs");
const React = require("react");
const ReactDOMServer = require("react-dom/server");
const sharp = require("sharp");
const fa = require("react-icons/fa");
// applyTheme comes from a pptxgenjs theme helper that is not part of this repository.
// Point PPTX_APPLY_THEME_PATH at your copy of it before running this script.
const { applyTheme } = require(process.env.PPTX_APPLY_THEME_PATH || "./apply_theme.js");

const OUT = process.argv[2];

const THEME = {
  name: "Packaging Factory",
  headFontFace: "Arial",
  bodyFontFace: "Calibri",
  colors: {
    dk1: "1C2630", lt1: "FFFFFF", dk2: "15303A", lt2: "EEF2F4",
    accent1: "0E7C7B", accent2: "E8912D", accent3: "5B6B78",
    accent4: "D3E8E7", accent5: "FBE9D3", accent6: "B23A48",
    hlink: "0E7C7B", folHlink: "5B6B78",
  },
};

async function icon(Comp, color = "#FFFFFF") {
  const svg = ReactDOMServer.renderToStaticMarkup(React.createElement(Comp, { color, size: 256 }));
  const buf = await sharp(Buffer.from(svg)).png().toBuffer();
  return "image/png;base64," + buf.toString("base64");
}

(async () => {
  const pres = new pptxgen();
  pres.layout = "LAYOUT_WIDE"; // 13.333 x 7.5
  pres.theme = { headFontFace: THEME.headFontFace, bodyFontFace: THEME.bodyFontFace };
  pres.title = "The Application Packaging Factory";
  const C = pres.SchemeColor;
  const W = 13.333, M = 0.6, CW = W - 2 * M;

  // ---------- Layouts ----------
  pres.defineSlideMaster({
    title: "TITLE_DARK",
    background: { color: C.text2 },
    objects: [
      { placeholder: { options: { name: "title", type: "title", x: M, y: 2.2, w: CW, h: 1.5, fontSize: 44, bold: true, color: C.background1, valign: "bottom", align: "left", margin: 0 }, text: "" } },
      { placeholder: { options: { name: "body", type: "body", x: M, y: 3.9, w: 10.5, h: 1.2, fontSize: 20, color: C.accent4, valign: "top", margin: 0 }, text: "" } },
    ],
  });
  pres.defineSlideMaster({
    title: "CONTENT",
    background: { color: C.background1 },
    objects: [
      { placeholder: { options: { name: "title", type: "title", x: M, y: 0.45, w: CW, h: 0.9, fontSize: 34, bold: true, color: C.text1, valign: "middle", align: "left", margin: 0 }, text: "" } },
      { text: { text: "Application Packaging Factory", options: { x: M, y: 7.0, w: 6, h: 0.3, fontSize: 10, color: C.accent3, margin: 0 } } },
    ],
    slideNumber: { x: 12.2, y: 7.0, w: 0.55, h: 0.3, fontSize: 10, color: C.accent3, align: "right" },
  });
  pres.defineSlideMaster({
    title: "CLOSING_DARK",
    background: { color: C.text2 },
    objects: [
      { placeholder: { options: { name: "title", type: "title", x: M, y: 0.6, w: CW, h: 0.9, fontSize: 36, bold: true, color: C.background1, valign: "middle", align: "left", margin: 0 }, text: "" } },
    ],
  });

  const I = {
    server: await icon(fa.FaServer), laptop: await icon(fa.FaLaptop),
    shield: await icon(fa.FaUserShield), layers: await icon(fa.FaLayerGroup),
    tools: await icon(fa.FaTools), question: await icon(fa.FaQuestionCircle),
    box: await icon(fa.FaBoxOpen), cloud: await icon(fa.FaCloudUploadAlt),
    code: await icon(fa.FaCodeBranch), robot: await icon(fa.FaRobot),
    owner: await icon(fa.FaUserTie), check: await icon(fa.FaCheckCircle),
    cogs: await icon(fa.FaCogs), headset: await icon(fa.FaHeadset),
    gift: await icon(fa.FaGift), lock: await icon(fa.FaLock), bullhorn: await icon(fa.FaBullhorn),
    arrow: await icon(fa.FaArrowRight, "#E8912D"),
  };

  const circleIcon = (s, img, x, y, d, fill, name) => {
    s.addShape(pres.shapes.OVAL, { x, y, w: d, h: d, fill: { color: fill }, line: { type: "none" }, objectName: name + " circle" });
    const p = d * 0.24;
    s.addImage({ data: img, x: x + p, y: y + p, w: d - 2 * p, h: d - 2 * p, altText: name, objectName: name + " icon" });
  };
  const card = (s, x, y, w, h, fill, name) =>
    s.addShape(pres.shapes.ROUNDED_RECTANGLE, { x, y, w, h, rectRadius: 0.12, fill: { color: fill }, line: { type: "none" }, objectName: name });
  const txt = (s, text, o) => s.addText(text, Object.assign({ isTextBox: true, margin: 0, color: C.text1, fontSize: 15, valign: "top" }, o));

  // ---------- 1. Title ----------
  pres.addSection({ title: "Why" });
  let s = pres.addSlide({ masterName: "TITLE_DARK", sectionTitle: "Why" });
  s.addText("The Application Packaging Factory", { placeholder: "title" });
  s.addText("Getting every approved app onto laptops quickly, safely and without local admin", { placeholder: "body" });
  circleIcon(s, I.box, M, 1.0, 0.9, C.accent1, "Package");
  s.addNotes("We are moving from a Citrix-managed estate to local laptops. This deck explains why application packaging needs a standard process, how the packaging factory works, and what we need from the business to make it run.");

  // ---------- 2. Shift ----------
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "Why" });
  s.addText("Laptops turn one image into many installs", { placeholder: "title" });
  const colW = 5.5, colY = 1.75, colH = 3.9;
  [[M, "Citrix today", I.server, C.accent3, [
      "Apps installed once on a managed image",
      "Every user inherits the same version",
      "Admins install; users never need rights",
    ]],
   [W - M - colW, "Laptops tomorrow", I.laptop, C.accent1, [
      "Every device is its own install target",
      "Without a standard: hand installs and local admin requests",
      "Versions drift and nobody records what was installed",
    ]]].forEach(([x, head, img, col, items], i) => {
    card(s, x, colY, colW, colH, C.background2, head + " card");
    circleIcon(s, img, x + 0.4, colY + 0.4, 0.8, col, head);
    txt(s, head, { x: x + 1.4, y: colY + 0.5, w: colW - 1.8, h: 0.6, fontSize: 22, bold: true, valign: "middle", fontFace: THEME.headFontFace });
    txt(s, items.map((t, k) => ({ text: t, options: { bullet: true, breakLine: k < items.length - 1 } })),
      { x: x + 0.4, y: colY + 1.55, w: colW - 0.8, h: colH - 1.9, fontSize: 17, paraSpaceAfter: 14 });
  });
  s.addImage({ data: I.arrow, x: W / 2 - 0.35, y: colY + colH / 2 - 0.35, w: 0.7, h: 0.7, altText: "becomes", objectName: "Shift arrow" });
  s.addNotes("In Citrix, IT installed an application once on a managed image and every user got it. On laptops, every device needs its own install. Without a standard, the fastest path becomes hand installs and local admin rights, which is exactly what we want to avoid.");

  // ---------- 3. Risks ----------
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "Why" });
  s.addText("Without a standard, four risks grow fast", { placeholder: "title" });
  const risks = [
    [I.shield, "Local admin sprawl", "Users granted admin rights to install apps widen the attack surface on every laptop."],
    [I.layers, "Version drift", "The same app at different versions means different bugs and harder support."],
    [I.tools, "Manual everything", "Without a package, every install, rebuild and fix is a hands-on visit."],
    [I.question, "No record", "Nobody can say what is installed, how it was installed, or who owns it."],
  ];
  const gW = (CW - 0.4) / 2, gH = 2.3;
  risks.forEach(([img, head, body], i) => {
    const x = M + (i % 2) * (gW + 0.4), y = 1.75 + Math.floor(i / 2) * (gH + 0.35);
    card(s, x, y, gW, gH, C.background2, head + " card");
    circleIcon(s, img, x + 0.4, y + 0.45, 0.8, C.accent2, head);
    txt(s, head, { x: x + 1.5, y: y + 0.45, w: gW - 1.9, h: 0.5, fontSize: 20, bold: true, fontFace: THEME.headFontFace });
    txt(s, body, { x: x + 1.5, y: y + 1.0, w: gW - 1.9, h: 1.1, fontSize: 16, color: C.accent3 });
  });
  s.addNotes("These are the problems we will see within months if every team installs apps their own way. Each one costs time in support and adds security risk.");

  // ---------- 4. Pillars ----------
  pres.addSection({ title: "How" });
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "How" });
  s.addText("The answer: a packaging factory", { placeholder: "title" });
  const pillars = [
    [I.box, "Standard", "Every install wrapped in PSADT 4.x: the same prompts and the same logs for every app."],
    [I.cloud, "Delivered", "Intune or the RMM installs every approved app. Nobody needs local admin."],
    [I.code, "Documented", "Scripts and detection live in the repo, binaries on the filer. The code is the record."],
    [I.robot, "Accelerated", "An AI skill drafts each package; a packager reviews, tests and owns it."],
  ];
  const pW = (CW - 3 * 0.35) / 4, pY = 1.75, pH = 4.3;
  pillars.forEach(([img, head, body], i) => {
    const x = M + i * (pW + 0.35);
    card(s, x, pY, pW, pH, C.accent4, head + " pillar");
    circleIcon(s, img, x + pW / 2 - 0.5, pY + 0.45, 1.0, C.accent1, head);
    txt(s, head, { x: x + 0.3, y: pY + 1.7, w: pW - 0.6, h: 0.5, fontSize: 22, bold: true, align: "center", fontFace: THEME.headFontFace });
    txt(s, body, { x: x + 0.3, y: pY + 2.4, w: pW - 0.6, h: 2.0, fontSize: 16 });
  });
  s.addNotes("Four ideas carry the whole model. Standard: one wrapper, PSADT 4.x. Delivered: Intune or RMM, never local admin. Documented: the package repo is the documentation. Accelerated: AI drafts, humans validate.");

  // ---------- 5. Flow ----------
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "How" });
  s.addText("From request to production in ten steps", { placeholder: "title" });
  const steps = [
    ["Request", "ServiceNow"], ["Approval", "Approver (TBD)"], ["Triage", "Definition of ready"],
    ["Clean VM staged", "PSADT 4.x template"], ["AI skill draft", "Packager reviews"],
    ["Local test", "As SYSTEM"], ["Intune test", "Install and uninstall"], ["UAT", "Owner signs off"],
    ["Change control", "Where required"], ["Production", "Available or required"],
  ];
  const gates = [1, 7];
  const sGap = 0.4, sW = (CW - 4 * sGap) / 5, sH = 1.35, r1 = 1.8, r2 = 3.95;
  const lineOpt = () => ({ color: THEME.colors.accent3, width: 1.5 });
  steps.forEach(([head, sub], i) => {
    const row = i < 5 ? 0 : 1, col = i % 5;
    const x = M + col * (sW + sGap), y = row ? r2 : r1;
    const gate = gates.includes(i), prod = i === 9;
    s.addShape(pres.shapes.ROUNDED_RECTANGLE, { x, y, w: sW, h: sH, rectRadius: 0.1,
      fill: { color: prod ? C.accent1 : gate ? C.accent5 : C.background2 },
      line: gate ? { color: C.accent2, width: 1.5 } : { type: "none" }, objectName: `Step ${i + 1}` });
    s.addShape(pres.shapes.OVAL, { x: x + 0.15, y: y + 0.15, w: 0.42, h: 0.42, fill: { color: prod ? C.background1 : gate ? C.accent2 : C.accent1 }, line: { type: "none" }, objectName: `Step ${i + 1} number` });
    txt(s, String(i + 1), { x: x + 0.15, y: y + 0.15, w: 0.42, h: 0.42, fontSize: 13, bold: true, align: "center", valign: "middle", color: prod ? C.accent1 : C.background1 });
    txt(s, head, { x: x + 0.15, y: y + 0.65, w: sW - 0.3, h: 0.35, fontSize: 15, bold: true, color: prod ? C.background1 : C.text1 });
    txt(s, sub, { x: x + 0.15, y: y + 0.97, w: sW - 0.3, h: 0.32, fontSize: 12, color: prod ? C.background1 : C.accent3 });
    if (col < 4) s.addShape(pres.shapes.LINE, { x: x + sW + 0.05, y: y + sH / 2, w: sGap - 0.1, h: 0, line: Object.assign(lineOpt(), { endArrowType: "triangle" }), objectName: `Arrow ${i + 1}` });
  });
  // connector from step 5 to step 6
  const x5 = M + 4 * (sW + sGap) + sW / 2, x6 = M + sW / 2, midY = r1 + sH + (r2 - r1 - sH) / 2;
  s.addShape(pres.shapes.LINE, { x: x5, y: r1 + sH, w: 0, h: midY - r1 - sH, line: lineOpt(), objectName: "Wrap down" });
  s.addShape(pres.shapes.LINE, { x: x6, y: midY, w: x5 - x6, h: 0, line: lineOpt(), objectName: "Wrap across" });
  s.addShape(pres.shapes.LINE, { x: x6, y: midY, w: 0, h: r2 - midY, line: Object.assign(lineOpt(), { endArrowType: "triangle" }), objectName: "Wrap into step 6" });
  // legend + caption
  s.addShape(pres.shapes.ROUNDED_RECTANGLE, { x: M, y: 5.75, w: 0.35, h: 0.3, rectRadius: 0.05, fill: { color: C.accent5 }, line: { color: C.accent2, width: 1.5 }, objectName: "Legend gate" });
  txt(s, "Gate owned by the business: approval before work starts, owner sign-off before release", { x: M + 0.5, y: 5.72, w: 11, h: 0.35, fontSize: 14, valign: "middle" });
  txt(s, "Failed tests and packaging defects loop back to step 5. Missing information goes back to the requestor and pauses the SLA clock.", { x: M, y: 6.2, w: CW, h: 0.6, fontSize: 14, color: C.accent3 });
  s.addNotes("Work only enters through an approved ServiceNow request, so the packaging team never sees unapproved work. The packager builds on a clean VM using the current PSADT 4.x template, lets the AI skill produce a first draft, and then reviews and tests it locally and in an Intune test group. The app owner runs UAT and signs off in writing. Only then do we follow change control and assign to production.");

  // ---------- 6. Ownership ----------
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "How" });
  s.addText("EUC delivers the app; the business owns it", { placeholder: "title" });
  const roles = [
    [I.owner, "App owner", "Requests and funds the app, tests every update, signs off UAT"],
    [I.check, "Approver (TBD)", "Approves each request before work reaches EUC"],
    [I.cogs, "EUC packaging", "Packages, tests and delivers through Intune; fixes packaging defects"],
    [I.headset, "ITSM & support", "Licence group workflows; application support after go-live"],
  ];
  const rW = (CW - 3 * 0.35) / 4, rY = 1.75, rH = 3.35;
  roles.forEach(([img, head, body], i) => {
    const x = M + i * (rW + 0.35);
    card(s, x, rY, rW, rH, C.background2, head + " card");
    circleIcon(s, img, x + 0.3, rY + 0.35, 0.8, i === 2 ? C.accent1 : C.accent3, head);
    txt(s, head, { x: x + 0.3, y: rY + 1.35, w: rW - 0.6, h: 0.45, fontSize: 19, bold: true, fontFace: THEME.headFontFace });
    txt(s, body, { x: x + 0.3, y: rY + 1.85, w: rW - 0.6, h: 1.4, fontSize: 15, color: C.accent3 });
  });
  card(s, M, 5.45, CW, 1.1, C.accent4, "Support boundary");
  txt(s, [
    { text: "EUC is not application support. ", options: { bold: true } },
    { text: "Every app has a named owner, technical owner and support team before work starts. App defects go to that support team; packaging defects come back to EUC." },
  ], { x: M + 0.35, y: 5.45, w: CW - 0.7, h: 1.1, fontSize: 16, valign: "middle" });
  s.addNotes("Ownership is the key change from the Citrix world. EUC owns getting the app onto the device. The business owns the app: its updates, its testing, its users and its support. Licence group membership is managed by the owner through ITSM workflows, not by EUC.");

  // ---------- 7. Access ----------
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "How" });
  s.addText("Who gets an app depends on its licence", { placeholder: "title" });
  const access = [
    [I.gift, "Approved freeware", "Available to all users in Company Portal", "Approved once by the approver", C.accent1],
    [I.lock, "Licensed", "Available to the app's directory group", "App owner and ITSM manage who is in the group", C.accent1],
    [I.bullhorn, "Required push", "Installed automatically with a deadline, piloted first", "Needs EUC approval and a change record", C.accent2],
  ];
  const aW = (CW - 2 * 0.4) / 3, aY = 1.75, aH = 4.3;
  access.forEach(([img, head, how, ctl, col], i) => {
    const x = M + i * (aW + 0.4);
    card(s, x, aY, aW, aH, C.background2, head + " card");
    circleIcon(s, img, x + 0.4, aY + 0.4, 0.9, col, head);
    txt(s, head, { x: x + 0.4, y: aY + 1.5, w: aW - 0.8, h: 0.5, fontSize: 22, bold: true, fontFace: THEME.headFontFace });
    txt(s, "HOW", { x: x + 0.4, y: aY + 2.2, w: aW - 0.8, h: 0.3, fontSize: 11, bold: true, color: C.accent3, charSpacing: 2 });
    txt(s, how, { x: x + 0.4, y: aY + 2.5, w: aW - 0.8, h: 0.8, fontSize: 16 });
    txt(s, "WHO CONTROLS ACCESS", { x: x + 0.4, y: aY + 3.35, w: aW - 0.8, h: 0.3, fontSize: 11, bold: true, color: C.accent3, charSpacing: 2 });
    txt(s, ctl, { x: x + 0.4, y: aY + 3.65, w: aW - 0.8, h: 0.8, fontSize: 16 });
  });
  s.addNotes("Freeware is simple: approve once, make it available to everyone. Licensed apps sit behind a directory group, and the app owner works with ITSM so users land in that group through a proper workflow. EUC delivers the app to whoever is in the group. Required pushes are the exception and need EUC approval.");

  // ---------- 8. Commitments ----------
  pres.addSection({ title: "Commitments" });
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "Commitments" });
  s.addText("What the factory commits to", { placeholder: "title" });
  const stats = [
    ["5 days", "SLA for a standard package, counted from request approval"],
    ["0", "local admin grants needed to install an approved app"],
    ["1", "wrapper, log location and user experience for every app"],
    ["100%", "of packaged apps have a named owner, technical owner and support team"],
  ];
  const tW = (CW - 3 * 0.35) / 4;
  stats.forEach(([big, label], i) => {
    const x = M + i * (tW + 0.35);
    card(s, x, 1.9, tW, 3.2, i === 0 ? C.accent1 : C.background2, "Stat " + big);
    txt(s, big, { x: x + 0.3, y: 2.2, w: tW - 0.6, h: 1.2, fontSize: 44, bold: true, fontFace: THEME.headFontFace, color: i === 0 ? C.background1 : C.accent1, valign: "middle" });
    txt(s, label, { x: x + 0.3, y: 3.6, w: tW - 0.6, h: 1.5, fontSize: 16, color: i === 0 ? C.background1 : C.text1 });
  });
  txt(s, "The SLA clock pauses while a request waits on the requestor. Complex packages (custom installers, drivers, licence activation) get a delivery date at triage. Apps under 10 users may stay a manual install when packaging will not pay back.",
    { x: M, y: 5.65, w: CW, h: 0.9, fontSize: 14, color: C.accent3 });
  s.addNotes("These are the promises EUC makes in return for complete, approved requests. The 5 day SLA starts at approval, not submission, and pauses whenever we are waiting on the requestor.");

  // ---------- 9. AI ----------
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "Commitments" });
  s.addText("AI drafts the package; people decide", { placeholder: "title" });
  const ai = ["Ticket inputs", "AI skill drafts", "Packager reviews", "Tested on VM and Intune", "Peer review, then repo"];
  const fW = (CW - 4 * 0.4) / 5;
  ai.forEach((t, i) => {
    const x = M + i * (fW + 0.4), human = i >= 2;
    s.addShape(pres.shapes.ROUNDED_RECTANGLE, { x, y: 1.8, w: fW, h: 1.0, rectRadius: 0.1, fill: { color: i === 1 ? C.accent5 : human ? C.accent4 : C.background2 }, line: { type: "none" }, objectName: "AI step " + (i + 1) });
    txt(s, t, { x: x + 0.15, y: 1.8, w: fW - 0.3, h: 1.0, fontSize: 15, bold: true, align: "center", valign: "middle" });
    if (i < 4) s.addShape(pres.shapes.LINE, { x: x + fW + 0.05, y: 2.3, w: 0.3, h: 0, line: { color: THEME.colors.accent3, width: 1.5, endArrowType: "triangle" }, objectName: "AI arrow " + (i + 1) });
  });
  txt(s, "Human in the loop from step 3 onward", { x: M + 2 * (fW + 0.4), y: 2.95, w: 3 * fW + 0.8, h: 0.35, fontSize: 13, color: C.accent1, bold: true, align: "center" });
  const half = (CW - 0.4) / 2;
  [[M, "What it speeds up", C.background2, [
      "First draft of the PSADT 4.x script in minutes",
      "Detection logic and Intune settings generated with it",
      "Consistent structure across every package",
    ]],
   [M + half + 0.4, "Controls", C.background2, [
      "No licence keys, credentials or internal names in prompts",
      "Raw AI output saved with each package for review",
      "Complex and custom installers led by an experienced packager",
    ]]].forEach(([x, head, fill, items]) => {
    card(s, x, 3.6, half, 2.95, fill, head + " card");
    txt(s, head, { x: x + 0.35, y: 3.85, w: half - 0.7, h: 0.45, fontSize: 19, bold: true, fontFace: THEME.headFontFace });
    txt(s, items.map((t, k) => ({ text: t, options: { bullet: true, breakLine: k < items.length - 1 } })),
      { x: x + 0.35, y: 4.45, w: half - 0.7, h: 1.95, fontSize: 15, paraSpaceAfter: 8 });
  });
  s.addNotes("The AI skill is how we get volume. It produces the first draft of the script, detection and Intune settings. A packager then reviews it against a checklist, tests it on a clean VM and in Intune, and a second packager reviews it before it is merged. Over time we will add more automation on the Intune side.");

  // ---------- 10. Repo ----------
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "Commitments" });
  s.addText("The code is the documentation", { placeholder: "title" });
  const lW = 6.0;
  card(s, M, 1.75, lW, 4.8, C.text2, "Repo tree");
  const tree = [
    "apps/<Vendor>/<App>/<Version>/",
    "  Invoke-AppDeployToolkit.ps1",
    "  Detection.ps1",
    "  app.json        Intune settings",
    "  docs/ai-output.md",
    "  docs/test-results.md",
    "  README.md",
    "",
    "\\\\XYZ\\AppSource\\<Vendor>\\<App>\\<Version>\\",
    "  Source\\      vendor installer",
    "  IntuneWin\\   uploaded content",
  ];
  txt(s, tree.map((t, k) => ({ text: t, options: { breakLine: k < tree.length - 1, color: k >= 8 ? C.accent5 : C.accent4 } })),
    { x: M + 0.4, y: 2.1, w: lW - 0.8, h: 4.2, fontSize: 15, fontFace: "Courier New" });
  const rx = M + lW + 0.5, rw = CW - lW - 0.5;
  const points = [
    ["Repo", "Scripts, detection, Intune settings, AI output and test results for every app and version."],
    ["Filer XYZ", "Installers and Intune content at the same vendor, app and version path. Never in the repo."],
    ["No drift", "There is no separate document to keep up to date, so the record matches what is deployed."],
    ["Next", "Repo metadata will drive more of the Intune setup automatically."],
  ];
  points.forEach(([head, body], i) => {
    const y = 1.8 + i * 1.2;
    txt(s, head, { x: rx, y, w: rw, h: 0.4, fontSize: 18, bold: true, color: i === 3 ? C.accent2 : C.accent1, fontFace: THEME.headFontFace });
    txt(s, body, { x: rx, y: y + 0.42, w: rw, h: 0.7, fontSize: 15 });
  });
  s.addNotes("Our documentation is the package itself. Anyone can open the app's folder and see exactly how it installs, how Intune detects it, what the AI produced and how it was tested. Binaries stay on the filer in a matching path.");

  // ---------- 11. Decisions ----------
  pres.addSection({ title: "Ask" });
  s = pres.addSlide({ masterName: "CONTENT", sectionTitle: "Ask" });
  s.addText("Decisions we need from leadership", { placeholder: "title" });
  const dec = [
    ["Approver", "Who approves app requests before they reach EUC"],
    ["Small-app threshold", "Confirm under 10 users and the criteria for manual installs"],
    ["Manual install elevation", "The controlled process and tool support uses for hand installs"],
    ["AI tool", "The approved AI tool and tenant under the AI use policy"],
    ["Standard changes", "Which deployments the CAB pre-approves"],
    ["Group naming", "Naming standard for licence and UAT groups"],
  ];
  const dW = (CW - 0.4) / 2, dH = 1.3;
  dec.forEach(([head, body], i) => {
    const x = M + (i % 2) * (dW + 0.4), y = 1.75 + Math.floor(i / 2) * (dH + 0.3);
    card(s, x, y, dW, dH, C.background2, head + " card");
    s.addShape(pres.shapes.OVAL, { x: x + 0.3, y: y + dH / 2 - 0.3, w: 0.6, h: 0.6, fill: { color: C.accent2 }, line: { type: "none" }, objectName: head + " number" });
    txt(s, String(i + 1), { x: x + 0.3, y: y + dH / 2 - 0.3, w: 0.6, h: 0.6, fontSize: 18, bold: true, align: "center", valign: "middle", color: C.background1 });
    txt(s, head, { x: x + 1.15, y: y + 0.2, w: dW - 1.4, h: 0.4, fontSize: 18, bold: true, fontFace: THEME.headFontFace });
    txt(s, body, { x: x + 1.15, y: y + 0.62, w: dW - 1.4, h: 0.55, fontSize: 15, color: C.accent3 });
  });
  s.addNotes("These six decisions are open in the governance standard. The approver role matters most: without it, unapproved work reaches the packaging team and the SLA means nothing.");

  // ---------- 12. Next steps ----------
  s = pres.addSlide({ masterName: "CLOSING_DARK", sectionTitle: "Ask" });
  s.addText("Next steps", { placeholder: "title" });
  const next = [
    "Confirm the approver and the open decisions",
    "Build the ServiceNow request form with the required fields",
    "Publish the PSADT 4.x template, package repo and filer structure",
    "Pilot the factory with the first apps from the Citrix migration list",
    "Report SLA, UAT pass rate and install success monthly",
  ];
  next.forEach((t, i) => {
    const y = 1.85 + i * 0.95;
    s.addShape(pres.shapes.OVAL, { x: M, y, w: 0.65, h: 0.65, fill: { color: C.accent2 }, line: { type: "none" }, objectName: "Next " + (i + 1) });
    txt(s, String(i + 1), { x: M, y, w: 0.65, h: 0.65, fontSize: 20, bold: true, align: "center", valign: "middle", color: C.background1 });
    txt(s, t, { x: M + 1.0, y, w: 10.5, h: 0.65, fontSize: 20, valign: "middle", color: C.background1 });
  });
  s.addNotes("If we agree the decisions on the previous slide, the factory can start with a pilot drawn from the Citrix migration list and report against its SLA from the first month.");

  await pres.writeFile({ fileName: OUT });
  await applyTheme(OUT, THEME);
  console.log("wrote", OUT);
})().catch(e => { console.error(e); process.exit(1); });
