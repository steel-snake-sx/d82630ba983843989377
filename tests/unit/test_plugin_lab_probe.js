/**
 * Unit test for Plugin Lab Diagnostic Probe & e.js regression detection.
 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const probeCode = fs.readFileSync('iLampa/Resources/plugins/plugin_lab_probe.js', 'utf8');
const eJsCode = fs.readFileSync('iLampa/Resources/plugins/e.js', 'utf8');
const menuItems = [];

// Set up simulated browser environment
function appendNode(node) {
    // Browser MutationObserver does not call back synchronously from append().
    globalObj.MutationObserverInstance.pending.push({ addedNodes: [node] });
}
function coreNode(action) {
    return { nodeType: 1, tagName: 'DIV', getAttribute: () => action };
}

const $ = function (selector) {
    if (typeof selector === 'string' && selector.indexOf('<li') >= 0) {
        // Parsing HTML string
        const actionMatch = selector.match(/data-action="([^"]+)"/);
        const action = actionMatch ? actionMatch[1] : null;
        const textMatch = selector.match(/<div class="menu__text">([^<]+)<\/div>/);
        const text = textMatch ? textMatch[1] : '';
        const item = {
            tagName: 'LI',
            className: 'menu__item selector',
            nodeType: 1,
            getAttribute: function (attr) { return attr === 'data-action' ? action : null; },
            textContent: text,
            handlers: {},
            on: function (event, handler) { this.handlers[event] = handler; }
        };
        return {
            on: function (evt, h) { item.on(evt, h); return this; },
            node: item
        };
    }
    if (selector === '.menu .menu__list') {
        return {
            eq: function (idx) {
                return {
                    append: function (wrapper) {
                        const node = wrapper.node || wrapper;
                        menuItems.push({ index: idx, node });
                        appendNode(node);
                    }
                };
            }
        };
    }
    return {
        show: function () {},
        hide: function () {},
        append: function () {},
        on: function () {}
    };
};

class MockMutationObserver {
    constructor(cb) {
        this.callback = cb;
        this.pending = [];
        globalObj.MutationObserverInstance = this;
    }
    observe() {}
    takeRecords() { return this.pending.splice(0); }
    deliver() {
        const records = this.takeRecords();
        if (records.length) this.callback(records);
    }
}

const globalObj = {
    appready: true,
    MutationObserver: MockMutationObserver,
    console: console,
    setTimeout: setTimeout,
    clearTimeout: clearTimeout,
    document: {
        body: { nodeType: 1 }
    },
    $: $,
    jQuery: $
};
globalObj.window = globalObj;
globalObj.global = globalObj;

// Verify that plugin tests cannot overwrite persisted user settings.
const persistedStorage = { account_user: 'real-user-value' };
globalObj.Lampa = {
    Storage: {
        set: (key, value) => { persistedStorage[key] = value; },
        get: (key, fallback) => Object.prototype.hasOwnProperty.call(persistedStorage, key)
            ? persistedStorage[key] : fallback,
        field: key => persistedStorage[key] || ''
    }
};
const context = vm.createContext(globalObj);
vm.runInContext(probeCode, context);

assert.ok(globalObj.__pluginLab, 'Plugin Lab probe should be defined');
assert.ok(globalObj.Lampa, 'Lampa namespace should be created');

// Background initialization must never be charged to a plugin.
globalObj.Lampa.Component.add('core_component', function () {});
globalObj.Lampa.Storage.get('background_key');
appendNode(coreNode('before_plugin'));
assert.equal(globalObj.__pluginLab.getReport().registeredComponents.length, 0);
assert.equal(Object.keys(globalObj.__pluginLab.getReport().apiTouches).length, 0);

// 2. Run e.js in the same context with the same attribution gate as WebKit.
globalObj.__pluginLab.beginPlugin('bundled://plugins/e.js');
globalObj.__ilampaExecutingPluginURL = 'bundled://plugins/e.js';
vm.runInContext(eJsCode, context);
globalObj.Lampa.Storage.set('account_user', 'script-attempt');
assert.equal(globalObj.Lampa.Storage.get('account_user'), 'script-attempt');
assert.equal(persistedStorage.account_user, 'real-user-value',
    'A plugin test must never write to persisted user settings');
globalObj.__pluginLab.endPlugin();
globalObj.__ilampaExecutingPluginURL = null;
// Asynchronous plugin callbacks must also remain isolated.
globalObj.Lampa.Storage.set('account_user', 'late-script-value');
assert.equal(persistedStorage.account_user, 'real-user-value');

// Post-execution Core activity cannot contaminate the finished plugin report.
globalObj.Lampa.Component.add('later_core_component', function () {});
globalObj.Lampa.Storage.get('background_key');
appendNode(coreNode('after_plugin'));
globalObj.MutationObserverInstance.deliver();
assert.equal(globalObj.__pluginLab.getReport().registeredComponents.length, 1);

// 3. Inspect report from probe
const report = globalObj.__pluginLab.getReport();
console.log('--- Plugin Lab Probe Report for e.js ---');
console.log('Registered Components:', JSON.stringify(report.registeredComponents, null, 2));
console.log('UI Failures:', JSON.stringify(report.uiFailures, null, 2));
console.log('DOM Additions:', JSON.stringify(report.domAdditions, null, 2));
console.log('Platform Queries:', JSON.stringify(report.platformQueries, null, 2));

// Verifications
assert.equal(report.registeredComponents.length, 1, 'Should register exit_m component');
assert.equal(report.registeredComponents[0].name, 'exit_m');
assert.equal(report.registeredComponents[0].hasNativeRenderer, false, 'exit_m should not have native renderer');
assert.deepEqual(Array.from(report.domAdditions, row => row.action), ['exit_r']);

// Registration and data-action alone are NOT proof of a UI or bridge failure.
assert.equal(report.uiFailures.length, 0, 'No speculative compatibility failures');
assert.ok(report.events.some(e => (e.message || '').includes('Custom component requires a real UI check')),
    'Diagnostic must record unverified custom UI without reporting a false failure');

// Verify the exact native JSON contract: event values are strings, including metadata.
const nativeReport = JSON.parse(JSON.stringify(report));
for (const event of nativeReport.events) {
    for (const [key, value] of Object.entries(event)) {
        assert.equal(typeof value, 'string', 'Native report event field ' + key + ' must be a string');
    }
    const metadata = JSON.parse(event.metadata);
    assert.equal(typeof metadata, 'object');
}
assert.ok(nativeReport.events.some(e => JSON.parse(e.metadata).name === 'exit_m'),
    'Nested registration metadata must survive serialization');

// The explicit exit action is platform-specific. A menu item on iOS must not
// be counted as proof the plugin can close the iOS application.
assert.equal(menuItems.length, 1);
const [exitItem] = menuItems;
assert.equal(exitItem.index, 1, 'The exit row must be inserted into the second menu group');
const activateExit = exitItem.node.handlers['hover:enter'];
assert.equal(typeof activateExit, 'function', 'The rendered row must have a Lampa activation callback');
const exitActions = [];
let platform = 'ios';
globalObj.Lampa.Activity.out = () => exitActions.push('out');
globalObj.Lampa.Platform.is = name => name === platform;
globalObj.Lampa.Android = { exit: () => exitActions.push('android-exit') };
activateExit();
assert.deepEqual(exitActions, ['out'], 'On iOS the callback requests leaving the Lampa activity, not closing the app');
platform = 'android';
activateExit();
assert.deepEqual(exitActions, ['out', 'out', 'android-exit'], 'Android branch calls its explicit platform API');

// No-op plugin must produce no registrations, API touches, or synthetic PASS.
globalObj.__pluginLab.beginPlugin('bundled://plugins/empty.js');
globalObj.__ilampaExecutingPluginURL = 'bundled://plugins/empty.js';
vm.runInContext('void 0;', context);
globalObj.__ilampaExecutingPluginURL = null;
globalObj.__pluginLab.endPlugin();
const emptyReport = globalObj.__pluginLab.getReport();
assert.equal(emptyReport.registeredComponents.length, 0);
assert.equal(emptyReport.registeredSettings.length, 0);
assert.equal(emptyReport.registeredSources.length, 0);
assert.equal(Object.keys(emptyReport.apiTouches).length, 0);
assert.equal(emptyReport.events.length, 0);

// Check non-destructive storage probe
const probeResult = globalObj.__pluginLab.probeSetting('test_param', 'val123');
assert.equal(probeResult.success, true);
assert.equal(probeResult.restoredValue, undefined);

// The opt-in UI phase must construct an actual plugin UI, not only count
// Component.add registrations. No start(), click() or native playback occurs.
globalObj.__pluginLab.beginPlugin('bundled://plugins/ui-fixture.js');
globalObj.__ilampaExecutingPluginURL = 'bundled://plugins/ui-fixture.js';
let uiCreateCalls = 0;
function ProbeFixtureComponent() {
    this.create = function () {
        uiCreateCalls++;
        const makeRow = n => ({
            nodeType: 1, tagName: 'DIV', className: 'selector',
            textContent: 'Source ' + n,
            getAttribute: () => null
        });
        return {
            nodeType: 1, tagName: 'DIV', className: 'source-list',
            textContent: '', getAttribute: () => null,
            querySelectorAll: () => [makeRow(1), makeRow(2), makeRow(3)]
        };
    };
}
globalObj.Lampa.Component.add('functional_fixture', ProbeFixtureComponent);
globalObj.__ilampaExecutingPluginURL = null;
globalObj.__pluginLab.endPlugin();
assert.equal(uiCreateCalls, 0, 'Registration alone must not instantiate a plugin');
assert.equal(globalObj.__pluginLab.probeRegisteredComponentUI(), 1);
const uiReport = globalObj.__pluginLab.getReport();
assert.equal(uiCreateCalls, 1, 'Behavioral probe must call a real create()');
assert.equal(uiReport.registeredComponents[0].instantiationSuccess, true);
assert.equal(uiReport.domAdditions.length, 3, 'Must report three real selector rows');
assert.ok(uiReport.events.some(e => e.category === '[ComponentUIProbe]' && e.level === 'SUCCESS'));
assert.equal(persistedStorage.account_user, 'real-user-value', 'Probe must preserve user storage');
globalObj.__pluginLab.clear();
assert.equal(globalObj.__pluginLab.getReport().registeredComponents.length, 0);

// A plugin callback may register UI after its original script has returned
// (e.g. Lampa.Listener.follow('app', ready)). Attribute ONLY callbacks that
// retain the exact plugin URL, not unrelated core activity.
globalObj.__pluginLab.beginPlugin('bundled://plugins/async-fixture.js');
globalObj.__pluginLab.endPlugin();
globalObj.__ilampaExecutingPluginURL = 'bundled://plugins/async-fixture.js';
globalObj.Lampa.Component.add('late_async_component', function () {});
globalObj.__ilampaExecutingPluginURL = null;
globalObj.Lampa.Component.add('unrelated_core_component', function () {});
const late = globalObj.__pluginLab.getReport();
assert.equal(late.registeredComponents.length, 1);
assert.equal(late.registeredComponents[0].name, 'late_async_component');
globalObj.__pluginLab.clear();

console.log('All Plugin Lab probe assertions passed successfully!');
