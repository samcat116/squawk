// The console. Every action is one call to /api, described in the README.

const view = document.getElementById("view");
const dialog = document.getElementById("dialog");
const toast = document.getElementById("toast");
let state;

// ---- Helpers

/** Makes an element. Text goes in as text, so names can hold anything. */
function h(tag, props = {}, ...children) {
  const element = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (value === undefined || value === null || value === false) continue;
    if (key.startsWith("on")) element.addEventListener(key.slice(2), value);
    else if (key === "style") element.style.cssText = value;
    else if (key === "value" || key === "checked") element[key] = value;
    else element.setAttribute(key, value === true ? "" : value);
  }
  element.append(...children.flat(9).filter((child) => child || child === 0));
  return element;
}

const button = (label, onclick, look = "") => h("button", { type: "button", class: `button ${look}`, onclick }, label);
const json = (value) => JSON.stringify(value, null, 2);
const plural = (count, one, many = `${one}s`) => `${count} ${count === 1 ? one : many}`;

async function api(method, path, body) {
  const response = await fetch(`/api/${path}`, {
    method,
    headers: body === undefined ? {} : { "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await response.text();
  const answer = text ? JSON.parse(text) : undefined;
  if (!response.ok) throw new Error(answer?.description ?? `HTTP ${response.status}`);
  return answer;
}

let toastTimer;
function say(message, bad = false) {
  toast.textContent = message;
  toast.className = bad ? "bad" : "";
  toast.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => (toast.hidden = true), bad ? 7000 : 3000);
}

/** Runs an action, shows what went wrong, and draws the page again. */
async function act(work, done) {
  try {
    const result = await work();
    if (done) say(typeof done === "function" ? done(result) : done);
    await refresh();
    return result;
  } catch (error) {
    say(error.message, true);
    await refresh();
  }
}

function hue(id) {
  let value = 7;
  for (const char of id) value = (value * 31 + char.codePointAt(0)) % 360;
  // Neighbors, such as the sample people, get colors far apart.
  return (value * 137) % 360;
}
const nameOf = (user) => [user.givenName, user.familyName].filter(Boolean).join(" ") || user.username;
const initials = (user) =>
  [user.givenName, user.familyName].filter(Boolean).map((name) => [...name][0]).join("") || user.username[0].toUpperCase();
const avatar = (user) => h("span", { class: "avatar", style: `--hue:${hue(user.id)}`, title: nameOf(user) }, initials(user));

function copyable(label, value) {
  const copy = async () => {
    await navigator.clipboard.writeText(value);
    say(`${label} copied`);
  };
  return h("div", { class: "copy" }, h("small", {}, label), h("button", { type: "button", title: `Copy ${value}`, onclick: copy }, value));
}

// ---- Dialogs

function field(label, name, value = "", { help, ...props } = {}) {
  return h("label", { class: "stack" }, label, h("input", { class: "field", name, value, autocomplete: "off", ...props }), help && h("small", {}, help));
}
function jsonField(label, name, value, help) {
  return h("label", { class: "stack" }, label, h("textarea", { class: "field", name, spellcheck: "false", "data-json": true, value: json(value) }), help && h("small", {}, help));
}
function check(label, name, checked, value = "on") {
  return h("label", { class: "check" }, h("input", { type: "checkbox", name, checked, value }), label);
}
function choice(label, name, value, options) {
  return h("label", { class: "stack" }, label, h("select", { class: "field", name }, options.map(([id, text]) => h("option", { value: id, selected: id === value }, text))));
}

/** Reads a JSON field, and marks it when it can't be read. */
function readJSON(input) {
  try {
    const value = JSON.parse(input.value.trim() || "{}");
    input.removeAttribute("aria-invalid");
    return value;
  } catch (error) {
    input.setAttribute("aria-invalid", "true");
    input.focus();
    throw new Error(`This isn't valid JSON: ${error.message}`);
  }
}

function ask({ title, body, save = "Save", submit, remove }) {
  const problem = h("p", { class: "problem", role: "alert", hidden: true });
  const attempt = async (work, message) => {
    try {
      // False keeps the dialog open.
      if ((await work()) === false) return;
      dialog.close();
      if (message) say(message);
      await refresh();
    } catch (error) {
      problem.textContent = error.message;
      problem.hidden = false;
    }
  };
  const form = h(
    "form",
    { onsubmit: (event) => { event.preventDefault(); attempt(() => submit(new FormData(form), form)); } },
    h("h1", {}, title), body, problem,
    h("div", { class: "dialog-foot" },
      remove && button("Delete", () => attempt(remove.work, remove.done), "danger"),
      button("Cancel", () => dialog.close(), "quiet"),
      h("button", { class: "button main" }, save)),
  );
  dialog.replaceChildren(form);
  dialog.showModal();
}

function editUser(user) {
  const groupIDs = user ? state.groups.filter((group) => group.memberIDs.includes(user.id)).map((group) => group.id) : [];
  ask({
    title: user ? nameOf(user) : "New person",
    save: user ? "Save" : "Add",
    body: [
      h("div", { class: "pair" }, field("First name", "givenName", user?.givenName), field("Last name", "familyName", user?.familyName)),
      h("div", { class: "pair" }, field("Username", "username", user?.username, { required: true }), field("Email", "email", user?.email, { type: "email" })),
      h("div", { class: "checks" }, check("Active", "active", user?.active ?? true), check("Email is verified", "emailVerified", user?.emailVerified ?? true)),
      state.groups.length > 0 && h("fieldset", {}, h("legend", {}, "Groups"),
        h("div", { class: "checks" }, state.groups.map((group) => check(group.name, "groupIDs", groupIDs.includes(group.id), group.id)))),
      h("details", { class: "more" }, h("summary", {}, "Extra claims and SCIM attributes"),
        jsonField("Claims", "claims", user?.claims ?? {}, "Added to the ID token and UserInfo. A claim here replaces the usual one."),
        jsonField("SCIM attributes", "scimAttributes", user?.scimAttributes ?? {}, "Added to the SCIM user in the same way.")),
      user && copyable("ID (the sub claim and SCIM externalId)", user.id),
    ],
    submit: (data, form) => {
      const body = {
        givenName: data.get("givenName").trim(), familyName: data.get("familyName").trim(),
        username: data.get("username").trim(), email: data.get("email").trim(),
        active: data.has("active"), emailVerified: data.has("emailVerified"), groupIDs: data.getAll("groupIDs"),
        claims: readJSON(form.elements.claims), scimAttributes: readJSON(form.elements.scimAttributes),
      };
      return user ? api("PUT", `users/${user.id}`, body) : api("POST", "users", body);
    },
    remove: user && { work: () => api("DELETE", `users/${user.id}`), done: `${nameOf(user)} deleted` },
  });
}

function editGroup(group) {
  ask({
    title: group ? group.name : "New group",
    save: group ? "Save" : "Add",
    body: [
      field("Name", "name", group?.name, { required: true }),
      h("fieldset", {}, h("legend", {}, "Members"),
        h("div", { class: "checks" }, state.users.map((user) => check(nameOf(user), "memberIDs", group?.memberIDs.includes(user.id), user.id)))),
    ],
    submit: (data) => {
      const body = { name: data.get("name").trim(), memberIDs: data.getAll("memberIDs") };
      return group ? api("PUT", `groups/${group.id}`, body) : api("POST", "groups", body);
    },
    remove: group && { work: () => api("DELETE", `groups/${group.id}`), done: `${group.name} deleted` },
  });
}

function editApplication(entry) {
  const app = entry?.application;
  const chosen = app?.scim.groupIDs;
  ask({
    title: app ? app.name : "New application",
    save: app ? "Save" : "Add",
    body: [
      field("Name", "name", app?.name, { required: true }),
      h("h2", {}, "Sign-in"),
      h("div", { class: "pair" }, field("Client ID", "clientID", app?.clientID, { placeholder: "Made up if empty" }), field("Client secret", "clientSecret", app?.clientSecret, { placeholder: "Made up if empty" })),
      h("label", { class: "stack" }, "Redirect URIs", h("textarea", { class: "field", name: "redirectURIs", rows: 2, value: (app?.redirectURIs ?? []).join("\n") }), h("small", {}, "One on each line. Leave it empty to accept any.")),
      field("Sign-in address", "signInURL", app?.signInURL, { type: "url", placeholder: "https://app.example.com/login/squawk", help: "Optional. Where the application starts a sign-in here. Lets you go back to the sign-in page and pick somebody else." }),
      field("Groups claim", "groupsClaim", app?.groupsClaim ?? "groups"),
      h("h2", {}, "Provisioning"),
      field("SCIM address", "baseURL", app?.scim.baseURL, { placeholder: "https://app.example.com/scim/v2" }),
      field("SCIM token", "token", "", { type: "password", autocomplete: "new-password", placeholder: entry?.hasSCIMToken ? "Saved. Type to replace it." : "The bearer token from the application" }),
      choice("Changes are sent as", "updateMethod", app?.scim.updateMethod ?? "patch", [["patch", "PATCH, only what changed"], ["put", "PUT, the whole resource"]]),
      check("Send every change right away", "automatic", app?.scim.automatic),
      h("fieldset", {}, h("legend", {}, "Who to send"),
        check("Only the people in these groups", "limited", Boolean(chosen)),
        h("div", { class: "checks", onchange: (event) => { if (event.target.checked) event.currentTarget.closest("form").elements.limited.checked = true; } },
          state.groups.map((group) => check(group.name, "groupIDs", chosen?.includes(group.id), group.id)))),
      h("details", { class: "more" }, h("summary", {}, "Signals"),
        field("Audience", "ssfAudience", app?.ssfAudience, { placeholder: "The client ID", help: "The aud claim of the events." }),
        app && field("Management token", "ssfToken", app.ssfToken, { help: "The application uses it to create and poll its streams." })),
    ],
    submit: (data) => {
      const body = {
        name: data.get("name").trim(), clientID: data.get("clientID").trim(),
        redirectURIs: data.get("redirectURIs").split("\n").map((line) => line.trim()).filter(Boolean),
        signInURL: data.get("signInURL").trim(), groupsClaim: data.get("groupsClaim").trim(), ssfAudience: data.get("ssfAudience").trim(),
        scim: {
          baseURL: data.get("baseURL").trim(), token: data.get("token").trim(), updateMethod: data.get("updateMethod"),
          automatic: data.has("automatic"), groupIDs: data.has("limited") ? data.getAll("groupIDs") : null,
        },
      };
      for (const name of ["clientSecret", "ssfToken"]) if (data.get(name)?.trim()) body[name] = data.get(name).trim();
      return app ? api("PUT", `applications/${app.id}`, body) : api("POST", "applications", body);
    },
    remove: app && { work: () => api("DELETE", `applications/${app.id}`), done: `${app.name} deleted` },
  });
}

function rawSCIM(app) {
  const answer = h("div", { class: "log", hidden: true });
  const example = { schemas: ["urn:ietf:params:scim:api:messages:2.0:PatchOp"], Operations: [{ op: "replace", value: { active: false } }] };
  ask({
    title: `SCIM request to ${app.name}`,
    save: "Send",
    body: [
      h("div", { class: "pair" }, choice("Method", "method", "GET", ["GET", "POST", "PUT", "PATCH", "DELETE"].map((name) => [name, name])),
        field("Path", "path", "Users", { required: true, help: "After the SCIM address." })),
      jsonField("Body", "body", example, "Left out of GET and DELETE."),
      answer,
    ],
    submit: async (data, form) => {
      const method = data.get("method");
      const body = { method, path: data.get("path") };
      if (!["GET", "DELETE"].includes(method)) body.body = readJSON(form.elements.body);
      const result = await api("POST", `applications/${app.id}/scim`, body);
      answer.hidden = false;
      answer.replaceChildren(h("p", {}, status(result.status, !result.problem), " ", result.problem), h("pre", {}, json(result.body)));
      return false;
    },
  });
}

const status = (code, ok) => h("span", { class: `tag ${ok ? "good" : "bad"}` }, code ?? (ok ? "OK" : "Failed"));

// ---- Pages

let search = "";
const pages = {
  people() {
    const list = h("ul", { class: "rows" });
    const draw = () => {
      const words = search.toLowerCase().split(/\s+/).filter(Boolean);
      const users = state.users.filter((user) => {
        const groups = state.groups.filter((group) => group.memberIDs.includes(user.id)).map((group) => group.name);
        const text = [nameOf(user), user.username, user.email, ...groups].join(" ").toLowerCase();
        return words.every((word) => text.includes(word));
      });
      list.replaceChildren(...users.map(personRow));
      if (!users.length) list.append(h("li", { class: "empty" }, state.users.length ? "Nobody matches." : "Nobody is here yet."));
    };
    draw();
    const addRandom = (count) => act(() => api("POST", "users/random", { count }), (users) => `${plural(users.length, "person", "people")} added`);
    return [
      h("div", { class: "head" }, h("h1", {}, "People"),
        h("input", { class: "field", type: "search", placeholder: "Filter", "aria-label": "Filter people", value: search, oninput: (event) => { search = event.target.value; draw(); } }),
        button("Add a random person", () => addRandom(1)), button("Add 25", () => addRandom(25)), button("New person", () => editUser(), "main")),
      h("div", { class: "panel" }, list),
    ];
  },

  groups() {
    return [
      h("div", { class: "head" }, h("h1", {}, "Groups"), button("New group", () => editGroup(), "main")),
      h("div", { class: "panel" },
        state.groups.length
          ? h("ul", { class: "rows" }, state.groups.map((group) => {
              const members = group.memberIDs.map((id) => state.users.find((user) => user.id === id)).filter(Boolean);
              return h("li", { class: "group-row" },
                h("div", { class: "identity" }, h("div", { class: "who" }, h("button", { type: "button", onclick: () => editGroup(group) }, group.name), h("small", {}, plural(members.length, "member")))),
                h("div", { class: "chips" }, members.slice(0, 12).map(avatar), members.length > 12 && h("span", { class: "chip" }, `${members.length - 12} more`)),
                h("div", { class: "actions" }, button("Edit", () => editGroup(group), "small")));
            }))
          : h("p", { class: "empty" }, "There are no groups.")),
    ];
  },

  applications() {
    return [
      h("div", { class: "head" }, h("h1", {}, "Applications"), button("New application", () => editApplication(), "main")),
      state.applications.length
        ? state.applications.map(applicationCard)
        : h("div", { class: "panel empty" }, h("p", {}, "Add the application you are testing to get a client ID, and to send it people and signals."),
            copyable("OIDC discovery, if sign-in is all you need. Any client ID and secret work.", `${state.issuer}/.well-known/openid-configuration`)),
    ];
  },

  signals: signalPage,
  activity: activityPage,

  settings() {
    const pick = h("select", { class: "field", id: "automatic", onchange: (event) => act(() => api("PUT", "settings", { automaticUserID: event.target.value || null }), "Saved") },
      h("option", { value: "" }, "Nobody, show the page"),
      state.users.map((user) => h("option", { value: user.id, selected: user.id === state.settings.automaticUserID }, nameOf(user))));
    const row = (title, text, control) => h("div", {}, h("div", {}, h("h2", {}, title), h("small", {}, text)), control);
    return [
      h("div", { class: "head" }, h("h1", {}, "Settings")),
      h("div", { class: "panel settings" },
        row(h("label", { for: "automatic" }, "Sign in automatically as"), "Skips the sign-in page, for tests that run without anybody watching.", pick),
        row("Signing key", `Tokens are signed with ${state.keyIDs[0]}. The key before it stays in the JWKS.`, button("Replace the key", () => act(() => api("POST", "keys/rotate"), "New tokens use a new key"))),
        row("Sample people", "Replaces everybody and all groups with the ones from the start. Applications stay, and are sent the change.",
          button("Bring back the samples", () => ask({ title: "Bring back the sample people?", save: "Replace everybody", body: h("p", {}, "Everybody you added or changed is lost."), submit: () => api("POST", "reset") }), "danger"))),
    ];
  },
};

function personRow(user) {
  const toggle = (group) => {
    const has = group.memberIDs.includes(user.id);
    const memberIDs = has ? group.memberIDs.filter((id) => id !== user.id) : [...group.memberIDs, user.id];
    return h("button", { type: "button", class: "chip", "aria-pressed": String(has), onclick: () => act(() => api("PUT", `groups/${group.id}`, { memberIDs })) }, group.name);
  };
  return h("li", { class: "person-row" },
    h("div", { class: "identity" }, avatar(user),
      h("div", { class: "who" },
        h("div", { class: "name-line" }, h("button", { type: "button", onclick: () => editUser(user) }, nameOf(user)), !user.active && h("span", { class: "tag off" }, "Disabled")),
        h("small", {}, user.email || user.username))),
    h("div", { class: "chips" }, state.groups.map(toggle)),
    h("div", { class: "actions" },
      button("Send a signal", () => { draft.userID = user.id; location.hash = "signals"; }, "small quiet"),
      button(user.active ? "Disable" : "Enable", () => act(() => api("PUT", `users/${user.id}`, { active: !user.active })), "small")));
}

function applicationCard(entry) {
  const app = entry.application;
  const streams = state.streams.filter((stream) => stream.applicationID === app.id);
  const sync = () => act(() => api("POST", `applications/${app.id}/sync`), (outcome) => {
    if (outcome.problems.length) throw new Error(outcome.problems.slice(0, 3).join(" · ") + (outcome.problems.length > 3 ? ` · and ${outcome.problems.length - 3} more` : ""));
    return outcome.changed ? `${plural(outcome.changed, "change")} sent` : "Nothing to send";
  });
  const provisioning = app.scim.baseURL
    ? [
        copyable("SCIM address", app.scim.baseURL),
        h("small", {}, `${entry.provisioned ? `${plural(entry.provisioned, "user or group", "users and groups")} over there.` : "Nothing sent yet."} ${app.scim.automatic ? "Changes are sent right away." : "Changes wait until you send them."}`),
        h("div", { class: "actions", style: "justify-content:flex-start" },
          button(entry.unsynced ? `Send ${plural(entry.unsynced, "change")}` : "Sync", sync, entry.unsynced ? "small main" : "small"),
          button("Send any request", () => rawSCIM(app), "small"),
          entry.provisioned > 0 && button("Forget", () => act(() => api("POST", `applications/${app.id}/forget`), "The next sync creates everything again"), "small quiet")),
      ]
    : [h("small", {}, "Off. Add the application's SCIM address to send it people and groups."), h("div", {}, button("Set up", () => editApplication(entry), "small"))];
  return h("section", { class: "panel app-card" },
    h("div", { class: "head" }, h("h2", {}, app.name), button("Edit", () => editApplication(entry), "small")),
    h("div", { class: "app-parts" },
      h("div", { class: "part" }, h("div", { class: "part-title" }, h("h3", {}, "Sign-in (OIDC)")),
        copyable("Discovery URL", `${state.issuer}/.well-known/openid-configuration`), copyable("Client ID", app.clientID), copyable("Client secret", app.clientSecret)),
      h("div", { class: "part" }, h("div", { class: "part-title" }, h("h3", {}, "Provisioning (SCIM)"), entry.unsynced > 0 && h("span", { class: "tag mark" }, `${entry.unsynced} waiting`)), provisioning),
      h("div", { class: "part" }, h("div", { class: "part-title" }, h("h3", {}, "Signals (SSF)")),
        copyable("Transmitter URL", state.issuer), copyable("Management token", app.ssfToken),
        streams.length ? streams.map(streamInfo) : h("small", {}, "No streams yet. The application creates them with this URL and token."))));
}

const statusNames = { enabled: "On", paused: "Paused", disabled: "Off" };
function streamInfo(stream) {
  const set = (value) => act(() => api("PUT", `streams/${stream.id}`, { status: value }), `Stream: ${statusNames[value].toLowerCase()}`);
  return h("div", { class: "stream" },
    h("div", { class: "part-title" }, h("b", {}, stream.pushURL ? "Push stream" : "Poll stream"),
      h("span", { class: `tag ${stream.status === "enabled" ? "good" : "bad"}` }, statusNames[stream.status]),
      stream.pending > 0 && h("span", { class: "tag" }, `${stream.pending} waiting`)),
    h("small", {}, `${plural(stream.events.length, "kind")} of events${stream.pushURL ? ` to ${stream.pushURL}` : ""}`),
    h("div", { class: "actions" },
      stream.status === "enabled" ? button("Pause", () => set("paused"), "small") : button("Turn on", () => set("enabled"), "small"),
      stream.status !== "disabled" && button("Turn off", () => set("disabled"), "small quiet"),
      button("Delete", () => act(() => api("DELETE", `streams/${stream.id}`), "Stream deleted"), "small quiet danger")));
}

// ---- Signals

/** What is being put together. It outlives a redraw. */
const draft = { userID: null, format: "email", type: null, payload: null, subject: null, streamIDs: null, fault: "", force: false, results: null };

const formats = [
  ["email", "Email address"], ["iss_sub", "Issuer and subject"], ["opaque", "The application's own user ID"],
  ["complex", "User and tenant (complex)"], ["custom", "Something else"],
];

function subjectFor(user, format) {
  const issuerSubject = { format: "iss_sub", iss: state.issuer, sub: user.id };
  switch (format) {
    case "email": return { format, email: user.email };
    case "iss_sub": return issuerSubject;
    case "complex": return { format, user: issuerSubject, tenant: { format: "opaque", id: "example" } };
    case "opaque": {
      const ids = (draft.streamIDs ?? []).map((id) => state.streams.find((stream) => stream.id === id)?.applicationID);
      const remote = ids.map((id) => state.remoteUserIDs[id]?.[user.id]).find(Boolean);
      return { format, id: remote ?? "(this person was not sent over SCIM)" };
    }
  }
}

function signalPage() {
  if (!state.streams.length) {
    return [h("div", { class: "head" }, h("h1", {}, "Signals")),
      h("div", { class: "panel empty" }, h("p", {}, "No application is listening yet. Give one the transmitter URL and management token of its card, and let it create a stream."),
        h("a", { class: "button", href: "#applications" }, "Applications"))];
  }
  const user = state.users.find((user) => user.id === draft.userID) ?? state.users[0];
  draft.userID = user?.id;
  draft.type ??= state.events[0].type;
  draft.payload ??= json(state.events.find((event) => event.type === draft.type)?.example ?? {});
  const known = state.streams.map((stream) => stream.id);
  draft.streamIDs = (draft.streamIDs ?? known).filter((id) => known.includes(id));
  if (draft.format !== "custom" && user) draft.subject = json(subjectFor(user, draft.format));

  const subject = h("textarea", { class: "field", rows: 5, spellcheck: "false", "aria-label": "Subject as JSON", value: draft.subject ?? "{}", oninput: (event) => { draft.subject = event.target.value; draft.format = "custom"; format.value = "custom"; } });
  const payload = h("textarea", { class: "field", rows: 9, spellcheck: "false", value: draft.payload, oninput: (event) => (draft.payload = event.target.value) });
  const redrawSubject = () => { if (draft.format !== "custom" && draft.userID) { draft.subject = json(subjectFor(state.users.find((user) => user.id === draft.userID), draft.format)); subject.value = draft.subject; } };
  const format = h("select", { class: "field", onchange: (event) => { draft.format = event.target.value; redrawSubject(); } }, formats.map(([id, text]) => h("option", { value: id, selected: id === draft.format }, text)));
  const type = h("input", { class: "field mono", "aria-label": "Event type", value: draft.type, oninput: (event) => (draft.type = event.target.value.trim()) });
  const results = h("div", { class: "part", role: "status" });
  const showResults = () => results.replaceChildren(...(draft.results ?? []).map((delivery) => h("p", { class: "result" },
    h("span", { class: `tag ${{ delivered: "good", queued: "good", failed: "bad" }[delivery.result] ?? ""}` }, { delivered: "Delivered", queued: "Queued", failed: "Failed", skipped: "Skipped" }[delivery.result]),
    h("span", {}, delivery.application, h("small", {}, delivery.detail ? ` ${delivery.detail}` : "")))));
  showResults();

  const pickEvent = (event) => { draft.type = event.type; type.value = event.type; draft.payload = json(event.example); payload.value = draft.payload; };
  const send = async () => {
    try {
      draft.results = await api("POST", "signals", {
        type: draft.type, subject: readJSON(subject), payload: readJSON(payload), streamIDs: draft.streamIDs, fault: draft.fault || undefined, force: draft.force,
      });
      showResults();
    } catch (error) { say(error.message, true); }
  };
  const faults = [["", "Nothing, a good event"], ["bad_signature", "Bad signature"], ["unknown_key", "Signed with an unknown key"], ["wrong_issuer", "Wrong issuer"], ["wrong_audience", "Wrong audience"], ["expired", "A month old"]];
  const appName = (stream) => state.applications.find((entry) => entry.application.id === stream.applicationID)?.application.name;

  return [
    h("div", { class: "head" }, h("h1", {}, "Signals")),
    h("div", { class: "signal" },
      h("div", { class: "panel" }, h("h2", {}, "What happened"),
        h("div", { class: "events" }, ["CAEP", "RISC"].map((family) => [h("h3", {}, family),
          state.events.filter((event) => event.family === family).map((event) => h("label", { class: "event" },
            h("input", { type: "radio", name: "event", checked: event.type === draft.type, onchange: () => pickEvent(event) }), h("b", {}, event.title), h("small", {}, event.meaning)))]))),
      h("div", { class: "panel" },
        h("div", { class: "pair" },
          h("label", { class: "stack" }, "To whom", h("select", { class: "field", onchange: (event) => { draft.userID = event.target.value; redrawSubject(); } }, state.users.map((user) => h("option", { value: user.id, selected: user.id === draft.userID }, nameOf(user))))),
          h("label", { class: "stack" }, "Named by", format)),
        subject,
        h("label", { class: "stack" }, "Event type", type),
        h("label", { class: "stack" }, "Details", payload, h("small", {}, "event_timestamp is added unless you set it.")),
        h("fieldset", {}, h("legend", {}, "Streams"), state.streams.map((stream) =>
          h("label", { class: "check" }, h("input", { type: "checkbox", checked: draft.streamIDs.includes(stream.id), onchange: (event) => {
            draft.streamIDs = event.target.checked ? [...draft.streamIDs, stream.id] : draft.streamIDs.filter((id) => id !== stream.id);
            redrawSubject();
          } }), `${appName(stream)}, ${stream.pushURL ? "push" : "poll"}`, stream.status !== "enabled" && h("span", { class: "tag bad" }, statusNames[stream.status])))),
        h("details", { class: "more", open: Boolean(draft.fault || draft.force) }, h("summary", {}, "Send it wrong on purpose"),
          h("label", { class: "stack" }, "Something wrong with it", h("select", { class: "field", onchange: (event) => (draft.fault = event.target.value) }, faults.map(([id, text]) => h("option", { value: id, selected: id === draft.fault }, text)))),
          h("p", { style: "margin-top:14px" }, h("label", { class: "check" }, h("input", { type: "checkbox", checked: draft.force, onchange: (event) => (draft.force = event.target.checked) }), "Send it even if the stream didn't ask for it"))),
        h("div", {}, button("Send the signal", send, "main")),
        results)),
  ];
}

// ---- Activity

let entries = [];
let kind = "";
const names = { oidc: "OIDC", scim: "SCIM", ssf: "SSF" };
function activityPage() {
  const list = h("ul", { class: "rows log", id: "log" });
  drawLog(list);
  return [
    h("div", { class: "head" }, h("h1", {}, "Activity"),
      h("select", { class: "field", "aria-label": "Show", onchange: (event) => { kind = event.target.value; drawLog(list); } },
        [["", "Everything"], ["oidc", "Sign-in (OIDC)"], ["scim", "Provisioning (SCIM)"], ["ssf", "Signals (SSF)"]].map(([id, text]) => h("option", { value: id, selected: id === kind }, text))),
      button("Clear", async () => { await api("DELETE", "activity"); entries = []; drawLog(list); })),
    h("div", { class: "panel" }, list),
  ];
}
function drawLog(list) {
  const shown = entries.filter((entry) => !kind || entry.kind === kind);
  list.replaceChildren(...shown.map(logRow));
  if (!shown.length) list.append(h("li", { class: "empty" }, "Nothing has happened yet. Sign-ins, SCIM requests and signals show up here as they happen."));
}
function logRow(entry) {
  const part = (title, value) => value !== undefined && h("div", {}, h("small", {}, title), h("pre", {}, typeof value === "string" ? value : json(value)));
  const again = async () => {
    try {
      const delivery = await api("POST", "signals/resend", { activityID: entry.id });
      say(`${{ delivered: "Delivered", queued: "Queued", failed: "Failed" }[delivery.result]}: ${delivery.detail ?? ""}`, delivery.result === "failed");
    } catch (error) { say(error.message, true); }
  };
  return h("li", {}, h("details", {},
    h("summary", {}, h("time", { class: "dim mono", datetime: entry.time }, new Date(entry.time).toLocaleTimeString([], { hour12: false })), h("span", { class: "tag" }, names[entry.kind]),
      h("span", { class: "title" }, entry.title), h("small", { class: "app" }, entry.application), status(entry.status, entry.ok)),
    h("div", { class: "detail" }, entry.request && h("code", {}, entry.request), entry.note && h("p", { class: entry.ok ? "dim" : "problem" }, entry.note),
      h("div", { class: "exchange" }, part("Sent by Squawk", entry.sent), part("Sent by the application", entry.received)),
      entry.token && h("div", { class: "actions", style: "justify-content:flex-start" }, button("Send the same event again", again, "small"), button("Copy the token", () => navigator.clipboard.writeText(entry.token).then(() => say("Token copied")), "small quiet")))));
}
async function pollActivity() {
  try {
    const fresh = await api("GET", `activity?after=${entries[0]?.id ?? 0}`);
    if (fresh.length) {
      entries = [...fresh.reverse(), ...entries].slice(0, 500);
      const list = document.getElementById("log");
      if (list) {
        // New rows go on top, so that the ones somebody opened stay open.
        list.querySelector(".empty")?.remove();
        list.prepend(...fresh.filter((entry) => !kind || entry.kind === kind).map(logRow));
      } else if (page() !== "signals") await refresh();
    }
  } catch { /* The server is restarting. The next round will tell. */ }
  setTimeout(pollActivity, 1500);
}

// ---- Drawing

const page = () => (pages[location.hash.slice(1)] ? location.hash.slice(1) : "people");
function draw() {
  const typing = document.activeElement?.matches?.("main input[type=search]") ? document.activeElement.selectionStart : null;
  view.replaceChildren(...pages[page()]().flat(9).filter(Boolean));
  for (const link of document.querySelectorAll("nav a:not(.brand)")) {
    link.toggleAttribute("aria-current", false);
    if (link.hash.slice(1) === page()) link.setAttribute("aria-current", "page");
  }
  if (typing !== null) { const input = view.querySelector("input[type=search]"); input?.focus(); input?.setSelectionRange(typing, typing); }
}
async function refresh() {
  state = await api("GET", "state");
  draw();
}
addEventListener("hashchange", () => refresh().then(() => { view.focus(); scrollTo(0, 0); }));
dialog.addEventListener("click", (event) => { if (event.target === dialog) dialog.close(); });

refresh().then(pollActivity, (error) => view.replaceChildren(h("p", { class: "problem" }, `Squawk doesn't answer: ${error.message}`)));
