"use strict";

const byId = (id) => document.getElementById(id);

function selectButton(buttons, active) {
  for (const button of buttons) {
    button.setAttribute("aria-pressed", String(button === active));
  }
}

// Leave all five instructions readable until the selector is ready.
function setupInstall() {
  const systems = document.querySelectorAll("[data-os]");
  const modes = document.querySelectorAll("[data-mode]");
  const panels = document.querySelectorAll("[data-install]");
  const status = byId("copyStatus");
  let system;
  let revision = 0;

  function show(os, method = modes[0]) {
    system = os;
    revision++;
    selectButton(systems, os);
    selectButton(modes, method);
    byId("modes").hidden = os.dataset.os === "mac";
    status.textContent = "";
    const selected = os.dataset.os + "-" + method.dataset.mode;
    for (const panel of panels) {
      panel.hidden = panel.dataset.install !== selected;
      for (const guide of panel.querySelectorAll("details")) guide.open = false;
    }
  }

  for (const panel of panels) {
    const copy = panel.querySelector("button");
    const code = panel.querySelector("code");
    const label = panel.querySelector("h3");
    label.hidden = true;
    copy.hidden = false;
    copy.addEventListener("click", async () => {
      const request = revision;
      try {
        await navigator.clipboard.writeText(code.textContent);
        if (request === revision) status.textContent = label.textContent + " command copied.";
      } catch {
        if (request !== revision) return;
        code.focus();
        const range = document.createRange();
        range.selectNodeContents(code);
        const selection = window.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
        status.textContent = "Command selected. Choose Copy from your browser menu.";
      }
    });
  }

  for (const button of systems) button.addEventListener("click", () => show(button));
  for (const button of modes) button.addEventListener("click", () => show(system, button));
  document.querySelector(".system").hidden = false;
  // Only choose an initial tab. Never store or send the platform, and leave
  // the same first tab as the static instructions on mobile or unknown hosts.
  const hint = navigator.userAgentData;
  const platform = hint?.platform || navigator.platform || "";
  const desktop = !hint?.mobile && !/Android|CrOS/i.test(navigator.userAgent || "");
  const initial = desktop && /^Win/i.test(platform) ? "windows"
    : desktop && /^Linux/i.test(platform) ? "linux" : "mac";
  show(Array.from(systems).find(button => button.dataset.os === initial) || systems[0]);
}

const missions = [
  {
    question: "Can we book a meeting for next week, Tuesday? No, I mean this week, Wednesday.",
    options: ["Next Tuesday", "This Wednesday"],
    answer: "This Wednesday",
    result: "Can we book a meeting for Wednesday this week?",
  },
  {
    question: "Meet next Friday? No, I mean this Monday.",
    options: ["This Monday", "Next Friday"],
    answer: "This Monday",
    result: "Meet this Monday?",
  },
  {
    question: "Book Tuesday next week, no I mean Wednesday, no I mean Thursday this week.",
    options: ["Wednesday", "Next Tuesday", "This Thursday"],
    answer: "This Thursday",
    result: "Book Thursday this week.",
  },
];

function setupQuest() {
  const box = byId("box");
  const choices = byId("choices");
  const next = byId("next");
  const feedback = byId("feedback");
  let index = 0;

  function score(count) {
    byId("stars").textContent = "★".repeat(count) + "☆".repeat(missions.length - count);
  }

  function round() {
    const mission = missions[index];
    box.classList.remove("sent");
    next.hidden = true;
    feedback.textContent = "";
    byId("level").textContent =
      "Delivery " + (index + 1) + " / " + missions.length + (index ? " · Illustration" : " · Beta example");
    byId("question").textContent = "“" + mission.question + "”";
    choices.replaceChildren();
    score(index);

    for (const option of mission.options) {
      const button = document.createElement("button");
      button.className = "btn ghost";
      button.textContent = option;
      button.addEventListener("click", () => {
        if (option !== mission.answer) {
          feedback.textContent = "That was an earlier date. Try the last correction.";
          return;
        }
        score(index + 1);
        box.classList.add("sent");
        const done = index + 1 === missions.length;
        feedback.textContent = (done ? "All 3 delivered! " : "Delivered! ") + "“" + mission.result + "”";
        button.classList.remove("ghost");
        for (const choice of choices.children) choice.disabled = true;
        next.textContent = done ? "Play again ↺" : "Next delivery →";
        next.hidden = false;
        next.focus();
      });
      choices.append(button);
    }
  }

  function start(at) {
    index = at;
    round();
    byId("question").focus();
  }

  byId("reset").addEventListener("click", () => start(0));
  next.addEventListener("click", () => start((index + 1) % missions.length));
  round();
  byId("sample").hidden = true;
  box.hidden = false;
}

function setupReplays() {
  const player = byId("film");
  if (!player) return;
  const clips = document.querySelectorAll("[data-clip]");
  for (const button of clips) {
    button.addEventListener("click", () => {
      selectButton(clips, button);
      player.pause();
      player.classList.toggle("vert", button.dataset.clip !== "tour");
      player.src = button.dataset.clip + ".mp4#t=0.3";
      player.setAttribute("aria-label", "Silent Mac beta replay · " + button.textContent);
      player.load();
    });
  }
  byId("replays").hidden = false;
}

setupInstall();
setupQuest();
setupReplays();
