import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const source = readFileSync(new URL("../../../engine/chromium/src/chrome/browser/solara/ac_agent_policy.cc", import.meta.url), "utf8");
const body = source.split('R"JS(((op,a)=>')[1].split("})(')JS")[0];
const hostile = "'\");globalThis.ran=true;(`\${1}\\雪";

class HTMLElement {
  constructor(innerText, localName = "button") {
    Object.assign(this, {innerText, localName, children: [], isConnected: true, clicks: 0});
  }
  matches(css) {
    return css.includes(":disabled") && this.disabled || css.includes("type=" + this.type + " i]");
  }
  getAttribute(key) { return key === "aria-label" ? this.label : null; }
  getBoundingClientRect() { return {x: 1, y: 2, width: 10, height: 20}; }
  checkVisibility() { return !this.hidden; }
  closest(css) {
    if (css.includes("[autocomplete]")) {
      const custom = this.formAssociated && css.includes(this.disabled ? ":disabled" : ":enabled");
      const marked = this.autocomplete != null && !css.includes("[autocomplete=" + this.autocomplete.toLowerCase() + " i]");
      return custom || marked || ["input", "textarea", "select"].includes(this.localName) ? this : null;
    }
    return css === "label" ? null : this;
  }
  querySelector(css) { return this.children.find(node => node.closest(css)) ?? null; }
  click() {
    this.clicks++;
    if (this.type === "checkbox") this.checked = !this.checked;
  }
  dispatchEvent(event) { (this.events ??= []).push(event.type); }
}
class HTMLInputElement extends HTMLElement {
  constructor(type, label) {
    super("", "input");
    Object.assign(this, {type, label, value: "", selectionStart: null, maxLength: -1});
  }
}
class HTMLTextAreaElement extends HTMLElement {}
class HTMLSelectElement extends HTMLElement {}

function fixture(...nodes) {
  const listeners = {};
  const document = {
    scrollingElement: {scrollHeight: 1000},
    querySelector: () => null, hasFocus: () => false,
    querySelectorAll(css) {
      if (css === "label") return nodes.filter(node => node.localName === "label");
      if (css.startsWith("a[href]")) return nodes.filter(node => node.localName !== "label");
      if (css === hostile) return [nodes[0]];
      assert.ok(css === "*" || css === "body *" || css.startsWith("a[href]"));
      return nodes;
    },
  };
  const globals = {
    HTMLElement, HTMLInputElement, HTMLTextAreaElement, HTMLSelectElement, document, crypto, btoa,
    Event, InputEvent: Event, scrollX: 0, scrollY: 0, getComputedStyle: () => ({}),
    scrollTo: ({top}) => globals.scrollY = Math.max(0, Math.min(top, 800)),
    scrollBy: ({top}) => globals.scrollTo({top:globals.scrollY + top}),
    addEventListener: (name, fn) => listeners[name] = fn,
    navigation: {addEventListener: (name, fn) => listeners[name] = fn},
  };
  const run = (op, args = {}) => {
    const result = runInNewContext("((op,a)=>" + body + "})('" + op + "'," + JSON.stringify(args) + ")", globals, {timeout: 1000});
    assert.equal(globals.ran, undefined);
    return JSON.parse(JSON.stringify(result));
  };
  return {run, nodes, listeners, globals};
}

test("references survive reorder but never follow a clone, another document or history", () => {
  const save = new HTMLElement("Save");
  const {run, nodes, listeners} = fixture(save, new HTMLElement("Save"));
  const listed = run("list_elements");
  const selector = listed.elements[0].ref;
  nodes.reverse();
  assert.equal(run("click", {selector}), true);
  assert.equal(save.clicks, 1);
  assert.equal(run("probe_element", {selector, visible:true}), true);
  assert.equal(run("capture_element", {selector}).width, 10);
  assert.equal(fixture(new HTMLElement("Save")).run("click", {selector}), "stale_ref");
  nodes[1] = new HTMLElement("Save");
  assert.equal(run("click", {selector}), "stale_ref");
  for (const event of ["currententrychange", "pagehide"]) {
    const ref = run("list_elements").elements[0].ref;
    listeners[event]();
    assert.equal(run("click", {selector:ref}), "stale_ref");
  }
  for (const prefix of ["label=", "text="]) {
    const conflict = run("click", {selector:prefix+"Save"});
    assert.equal(conflict.matches.elements.length, 2);
    assert.equal(new Set(conflict.matches.elements.map(e => e.ref)).size, 2);
  }
  assert.ok(nodes.every(node => !node.clicks));
});

test("bounded discovery and conflict details never read password values", () => {
  const password = new HTMLInputElement("password", "Login");
  Object.defineProperty(password, "value", {get() { throw Error("read password"); }});
  const {run} = fixture(password, ...Array.from({length:100}, () => new HTMLElement("Login")));
  const list = run("list_elements");
  assert.equal(list.untrusted, true);
  assert.equal(list.elements.length, 100);
  assert.equal(list.truncated, true);
  assert.equal(list.elements[0].state, "password");
  assert.deepEqual(run("click", {selector:"label=Login"}).matches, list);
});

test("hostile CSS, names and form values remain data, preflight precedes writes", () => {
  const field = new HTMLInputElement("text", hostile);
  const {run} = fixture(field);
  const selector = run("list_elements").elements[0].ref;
  assert.equal(run("type_text", {selector:"label="+hostile, text:hostile}), true);
  assert.equal(field.value, hostile);
  const fields = [{selector, value:"new"}];
  assert.equal(run("fill_form", {fields, selectors:[selector, hostile]}), false);
  assert.equal(field.value, hostile);
  assert.equal(run("fill_form", {fields, selectors:[selector]}), true);
  assert.equal(field.value, "new");
  assert.equal(run("click", {selector:hostile}), true);
  assert.equal(field.clicks, 1);
});

test("checkbox and menu changes are idempotent and disabled options fail", () => {
  const box = new HTMLInputElement("checkbox", "Agree");
  const menu = new HTMLSelectElement("", "select");
  menu.label = "Plan";
  const option = Object.assign(new HTMLElement("Gold"), {index:1, label:"Gold", value:"g", closest:() => menu});
  menu.options = [option];
  Object.defineProperty(option, "selected", {get:() => menu.selectedIndex === 1});
  const {run} = fixture(box, menu);
  for (const op of ["check_box", "check_box", "uncheck_box"]) assert.equal(run(op, {selector:"label=Agree"}), true);
  assert.equal(box.clicks, 2);
  option.disabled = true;
  assert.equal(run("select_option", {selector:"label=Plan", option:"Gold"}), "no_option");
  option.disabled = false;
  for (const value of ["Gold","g"]) assert.equal(run("select_option", {selector:"label=Plan", option:value}), true);
  assert.deepEqual(menu.events, ["input","change"]);
});

test("scroll direction, limits and blocked movement", () => {
  const {run, globals} = fixture();
  assert.equal(run("scroll_page", {by:-10}), "no_scroll");
  assert.equal(run("scroll_page", {by:300}), true);
  assert.equal(globals.scrollY, 300);
  assert.equal(run("scroll_page", {edge:"bottom"}), true);
  assert.equal(globals.scrollY, 800);
  assert.equal(run("scroll_page", {edge:"bottom"}), "no_scroll");
  assert.equal(run("scroll_page", {edge:"top"}), true);
  assert.equal(globals.scrollY, 0);
  assert.equal(run("scroll_page", {by:1, edge:"top"}), false);
});

test("label lookup indexes the document once without scanning labels per control", () => {
  const buttons = Array.from({length:500}, (_, i) => new HTMLElement(String(i)));
  let reads = 0;
  for (const button of buttons) Object.defineProperty(button, "labels", {get() { reads++; return []; }});
  const {run} = fixture(...buttons);
  assert.equal(run("click", {selector:"label=499"}), true);
  assert.equal(reads, 0);
});

test("visible labels operate styled checkboxes and preserve inline words", () => {
  const box = new HTMLInputElement("checkbox");
  box.hidden = true;
  const label = Object.assign(new HTMLElement("Email", "label"), {control:box, contains:() => true});
  box.contains = () => false;
  box.labels = [label];
  const {run, globals} = fixture(label, box);
  globals.NodeFilter = {SHOW_TEXT:4, SHOW_ELEMENT:1};
  globals.document.createTreeWalker = () => {
    const parts = ["E", "mail"];
    return {nextNode() {
      this.currentNode = parts.length && {nodeType:3, data:parts.shift(), parentElement:label};
      return this.currentNode;
    }};
  };
  assert.equal(run("check_box", {selector:"label=Email"}), true);
  assert.equal(box.checked, true);
  box.hidden = false;
  assert.equal(run("list_elements").elements[0].name, "Email");
});

test("text finds a wrapped menu label without including its options", () => {
  const menu = new HTMLSelectElement("Free\nGold", "select");
  const label = Object.assign(new HTMLElement("Plan\nFree\nGold", "label"), {
    control:menu, contains:() => true, closest:css => css === "label" ? label : null,
  });
  menu.contains = text => text.parentElement === menu;
  const {run, globals} = fixture(label, menu);
  globals.NodeFilter = {SHOW_TEXT:4, SHOW_ELEMENT:1};
  globals.document.createTreeWalker = () => {
    const parts = [{nodeType:3, data:"Plan", parentElement:label}, {nodeType:3, data:"Free", parentElement:menu}];
    return {nextNode() { return this.currentNode = parts.shift(); }};
  };
  assert.equal(run("probe_element", {selector:"text=Plan"}), true);
});

test("scroll verifies clipping inside the viewport", () => {
  const button = new HTMLElement("End");
  const container = button.parentElement = new HTMLElement("", "div");
  container.getBoundingClientRect = () => ({left:0, right:200, top:0, bottom:40});
  button.getBoundingClientRect = () => ({width:60, height:20, left:5, right:65, top:208, bottom:228});
  button.scrollIntoView = () => {};
  const {run, globals} = fixture(button);
  Object.assign(globals, {innerHeight:600, innerWidth:800, getComputedStyle:() => ({overflowY:"clip", overflowX:"visible"})});
  assert.equal(run("scroll_page", {selector:"text=End"}), "no_scroll");
  button.scrollIntoView = () => button.getBoundingClientRect = () => ({width:60, height:20, left:5, right:65, top:20, bottom:40});
  assert.equal(run("scroll_page", {selector:"text=End"}), true);
});

test("a changed password type, textarea, card editor and enclosing button never supply names", () => {
  const field = new HTMLInputElement("password");
  field.type = "button";
  const area = new HTMLTextAreaElement("AgentFake87", "textarea");
  const editor = Object.assign(new HTMLElement("4111111111111111", "div"), {autocomplete:"cc-number"});
  const wrapper = Object.assign(new HTMLElement("AgentFake87"), {children:[area]});
  Object.defineProperty(field, "value", {get() { throw Error("read former password"); }});
  const {run} = fixture(field, area, editor, wrapper);
  assert.deepEqual(run("list_elements").elements.map(row => row.name), ["", "", "", ""]);
  assert.equal(run("click", {selector:"text=AgentFake87"}), "no_match");
});

test("custom fields and marked editors stay private while rich text remains readable", () => {
  const custom = Object.assign(new HTMLElement("Private", "payment-box"), {formAssociated:true});
  const disabled = Object.assign(new HTMLElement("Private", "payment-box"), {formAssociated:true, disabled:true});
  const wrapper = Object.assign(new HTMLElement("Private"), {children:[custom]});
  const editors = [undefined, "ON", "off", "off cc-number", ""].map(autocomplete =>
    Object.assign(new HTMLElement("Draft", "div"), {isContentEditable:true, autocomplete}));
  const {run} = fixture(custom, disabled, wrapper, ...editors);
  assert.deepEqual(run("list_elements").elements.map(row => row.name), ["", "", "", "Draft", "Draft", "Draft", "", ""]);
  assert.equal(run("click", {selector:"text=Private"}), "no_match");
});
