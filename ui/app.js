"use strict";

const ps   = (msg) => window.chrome.webview.postMessage(msg);
const onPs = (cb)  => window.chrome.webview.addEventListener('message', e => cb(JSON.parse(e.data)));

// v1.0.8 audit WARNING ui B9: in-app modal replaces window.confirm. The
// native confirm pauses the WebView2 message pump for the modal's lifetime,
// blocking incoming chrome.webview messages from C# (build progress, cleanup
// progress, etc.). Custom overlay maintains same UX without the pause.
function showUpdateConfirmModal(pending, onInstall) {
    const modal = document.getElementById('update-confirm-modal');
    if (!modal) return;
    const versionEl = document.getElementById('update-confirm-version');
    const notesEl = document.getElementById('update-confirm-notes');
    const cancelBtn = document.getElementById('update-confirm-cancel');
    const installBtn = document.getElementById('update-confirm-install');
    if (!versionEl || !notesEl || !cancelBtn || !installBtn) return;

    versionEl.textContent = `Version ${pending.version}`;
    const notes = (pending.changelog || '').slice(0, 400);
    const trail = pending.changelog && pending.changelog.length > 400 ? '\n...' : '';
    notesEl.textContent = notes + trail;

    cancelBtn.onclick = () => modal.close();
    installBtn.onclick = () => { modal.close(); onInstall(); };

    // A modal <dialog> closes on Escape and keeps the page behind it out of reach of the keyboard.
    modal.showModal();
    installBtn.focus();
}

// Theme — stored in localStorage (key 'tiny11-theme'). On first run, read system preference.
// Persistence lives in the WebView2 userdata folder, %LOCALAPPDATA%\tiny11options-data\webview2-userdata\.
function detectSystemTheme() {
    return window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
}
function applyTheme(theme) {
    document.documentElement.dataset.theme = theme;
    const btn = document.getElementById('theme-toggle');
    if (btn) {
        btn.textContent = theme === 'dark' ? '\u{1F319}' : '\u{2600}\u{FE0F}';
        btn.title = theme === 'dark' ? 'Switch to light theme' : 'Switch to dark theme';
    }
}
// Notify the WPF host of the current theme so it can apply DWMWA_USE_IMMERSIVE_DARK_MODE
// to the Windows-managed title bar. JS owns the theme model; this message is purely a
// chrome-rendering hint. No response expected.
function notifyHostThemeChanged(theme) {
    try { ps({ type: 'theme-changed', payload: { theme: theme } }); } catch (_) { /* WebView2 not ready yet — initial apply happens C#-side from system theme until JS boots */ }
}

function initTheme() {
    const stored = localStorage.getItem('tiny11-theme');
    const theme = (stored === 'light' || stored === 'dark') ? stored : detectSystemTheme();
    applyTheme(theme);
    notifyHostThemeChanged(theme);
    document.getElementById('theme-toggle').addEventListener('click', () => {
        const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
        localStorage.setItem('tiny11-theme', next);
        applyTheme(next);
        notifyHostThemeChanged(next);
    });
}

// True while renderStep swaps the content. Taking the focused field out of the page makes the browser fire its change and
// blur events in the middle of the swap; they must not save a half-typed value or start another render.
let swapping = false;

// DOM construction helper. children may be strings (textContent) or DOM nodes.
function el(tag, attrs, ...children) {
    const e = document.createElement(tag);
    // `committed` is the value the app knows. A field whose value differs from it holds text the user is still typing.
    if (tag === 'input') e.addEventListener('change', () => { if (!swapping) e.committed = e.value; });
    if (attrs) {
        for (const [k, v] of Object.entries(attrs)) {
            if (v == null || v === false) continue;
            if (k === 'class')          e.className = v;
            else if (k === 'data')       Object.entries(v).forEach(([dk, dv]) => e.dataset[dk] = dv);
            else if (k === 'checked')    e.checked = !!v;
            else if (k === 'disabled')   e.disabled = !!v;
            else if (k === 'value')      e.value = v;
            else if (k.startsWith('on')) e.addEventListener(k.slice(2).toLowerCase(), ev => { if (!swapping) v(ev); });
            else                          e.setAttribute(k, v);
        }
    }
    for (const c of children.flat()) {
        if (c == null || c === false) continue;
        if (typeof c === 'string' || typeof c === 'number') {
            e.appendChild(document.createTextNode(String(c)));
        } else {
            e.appendChild(c);
        }
    }
    if (tag === 'input') e.committed = e.value;
    return e;
}

const state = {
    catalog: window.__tinyCatalog,
    selections: {},
    step: 'source',
    source: null,
    edition: null,
    editions: null,
    scratchDir: window.__autoScratchPath || null,
    outputPath: null,
    // v1.0.9: tracks whether outputPath is still the auto-derived value
    // (see buildAutoOutputPath) vs a user-customized one.
    // autofillOutputPath only writes to outputPath
    // when this is true. User input or Browse-result flips it false.
    outputPathIsAuto: true,
    unmountSource: true,
    fastBuild: true,
    installPostBootCleanup: true,
    // A13 (v1.0.3): Step 1 build logging. Logging is on by default in the GUI
    // (matches the user's stated UX: zero-friction debugging artifact); append
    // is off by default so the log file is overwritten per build unless the
    // user explicitly opts in to accumulation. Per-session like fastBuild --
    // resets to defaults on every launcher restart, NOT persisted in profile
    // JSON or settings.json.
    logBuildOutput: true,
    appendLog: false,
    coreMode: false,
    enableNet35: false,
    drilledCategory: null,
    search: '',
    profileStatus: null,       // { kind: 'progress' | 'success' | 'error', message } of the last profile save or load
    openFolderError: '',
    building: false,
    validating: false,         // true while we're awaiting iso-validated / iso-error
    // v1.0.9 smoke 2: path validation (parallels iso-validated pattern).
    // Empty string = OK; non-empty = error message.
    // v1.0.9 smoke 5: sourceError moved from DOM textContent into state so it
    // survives renderStep() calls triggered by validated-scratch / validated-output
    // (otherwise the ISO source error vanishes when an unrelated field validates).
    sourceError: '',
    scratchError: '',
    outputError: '',
    outputExists: false,       // the output ISO is there already, so the build will replace it
    validatingScratch: false,
    validatingOutput: false,
    validatingStart: 0,        // Date.now() when validation kicked off — drives the elapsed counter
    completed: null,
    // The ISO of the last finished build. Every cleanup names it, so the cleanup script can refuse to delete it.
    // state.outputPath will not do: it can be edited after the build.
    lastBuiltIso: '',
    progress: null,
    buildWarnings: [],         // what the running or last build warned about
    canceling: false,          // from the Cancel click until the launcher answers, which is when the build has ended
    cancelError: '',
    buildError: null,
    buildDetailsOpen: false,
    // mount-state tracking for the cancel-cleanup button. PS pipeline emits
    // build-progress {phase: 'mount-state', mountActive, mountDir, sourceDir}
    // when install.wim is mounted, and clears it on unmount. The cleanup
    // section renders only when mountActive === true; mountDir/sourceDir
    // are carried in the marker so JS doesn't have to derive them (Core
    // and Worker use different scratch-layout conventions).
    mountActive: false,
    // The last build left work folders behind: the launcher looks when a build ends. Also true without a mount, as after
    // a cancel during the copy, when gigabytes are there already.
    leftover: false,
    partialIso: '',  // the incomplete ISO that a canceled build left; no cleanup deletes it, the next build does
    mountDir: null,
    sourceDir: null,
    // Cleanup spinner flow (2026-05-11 redesign): when the user invokes
    // cleanup, the wizard navigates back to Step 3 (renderBuild) and shows an
    // inline spinner + status row above the Build ISO button. Build ISO stays
    // disabled while `cleaning` is true and re-enables once status reaches
    // 'success'. `pendingCleanupAfterCancel` chains start-cleanup off the
    // build-error marker we receive after a cancel-build, so the cleanup
    // script doesn't race a still-mounted DISM in the build subprocess.
    cleaning: false,
    cleanupStatus: null,
    beforeBuild: {},  // mountActive, leftover, partialIso and cleanupStatus, as they were when Build ISO was clicked
    pendingCleanupAfterCancel: false,
    updateApplying: false,     // from the Install click until the app restarts or the update fails
    updateError: '',
};

// Snapshot of selections taken when "Save profile..." is clicked, used after the
// browse-save-file dialog returns a path. Decouples user click time from dialog
// completion so concurrent state changes (rare) can't poison the saved profile.
let pendingSaveProfileSelections = null;

// Validation status line machinery. A permanent "ISO/DVD state: <message>" row
// sits below the editions dropdown — the trailing message portion changes by
// state. The line never appears/disappears so the surrounding layout never
// shifts (an earlier inline-spinner attempt changed the dropdown row width as
// the status text grew; this design fixes that).
//
// State -> message mapping:
//   no source                : "No ISO or DVD loaded"
//   validating (0-2s)        : "Mounting iso..."
//   validating (2-5s)        : "Mounting iso... finished. Determining editions..."
//   validating (5s+)         : "Mounting iso... finished. Determining editions... (Ns)"
//                              N ticks every 5s (5, 10, 15...) so users see the
//                              elapsed time is progressing, not stuck.
//   editions loaded          : "Loaded — N edition(s) detected"
//
// The validate-iso round-trip (mount + Get-Tiny11Editions + dismount) can take
// up to ~10s on retail multi-edition ISOs.
let validationTimerId = null;

function computeIsoStatusText() {
    if (state.validating) {
        const elapsed = Math.floor((Date.now() - state.validatingStart) / 1000);
        if (elapsed < 2) return 'Mounting iso...';
        const tick = Math.floor(elapsed / 5) * 5;
        return (tick >= 5)
            ? `Mounting iso... finished. Determining editions... (${tick}s)`
            : 'Mounting iso... finished. Determining editions...';
    }
    if (state.editions && state.editions.length > 0) {
        const count = state.editions.length;
        return `Loaded — ${count} edition${count === 1 ? '' : 's'} detected`;
    }
    return 'No ISO or DVD loaded';
}

function startValidationSpinner() {
    state.validating = true;
    state.validatingStart = Date.now();
    if (validationTimerId) clearInterval(validationTimerId);
    // Re-render once now so the spinner ring appears next to the status text,
    // then tick the text every second without re-rendering the whole step.
    renderStep();
    validationTimerId = setInterval(updateValidationSpinnerText, 1000);
}

function stopValidationSpinner() {
    state.validating = false;
    if (validationTimerId) { clearInterval(validationTimerId); validationTimerId = null; }
}

// The one way to set the source. Whatever was read from the previous ISO goes with it, so a build can never pair a new
// ISO with an edition of the old one.
function setSource(path) {
    state.source = path.trim();
    state.editions = null;
    state.edition = null;
    if (!state.source) {
        stopValidationSpinner();
        state.sourceError = 'Source is required.';
        renderStep();
        return;
    }
    state.sourceError = '';
    ps({ type: 'validate-iso', payload: { path: state.source } });
    startValidationSpinner();
}

function dispatchScratchValidation(path) {
    state.validatingScratch = true;
    ps({ type: 'validate-scratch', payload: { path } });
}

function dispatchOutputValidation(path) {
    state.validatingOutput = true;
    ps({ type: 'validate-output', payload: { path } });
}

// The path may never have been checked (the prefilled one is not), and an ISO may have appeared there since.
function checkOutputForBuildStep() {
    state.outputExists = false;
    dispatchOutputValidation(state.outputPath);
}

function updateValidationSpinnerText() {
    const node = document.getElementById('iso-status-text');
    if (!node) return;
    node.textContent = computeIsoStatusText();
}

// v1.0.9: pure helper that computes the auto-derived Output ISO path from
// scratchDir + coreMode. Returns null when scratchDir is empty (caller
// should handle / skip). Used by autofillOutputPath.
//
// The default scratch folder is a hidden place under %LOCALAPPDATA%, so its ISO goes to the user's own
// "<Documents>\tiny11_outputs". With a scratch folder the user picked, "<X>\my-scratch", it goes beside that folder:
// "<X>\tiny11.iso".
function buildAutoOutputPath() {
    if (!state.scratchDir) return null;
    const trimmed = state.scratchDir.replace(/[\\/]+$/, '');
    const filename = state.coreMode ? 'tiny11core.iso' : 'tiny11.iso';
    if (state.scratchDir === window.__autoScratchPath && window.__defaultOutputFolder) return `${window.__defaultOutputFolder}\\${filename}`;
    // Use whichever separator the scratchDir already uses; default to backslash on Windows.
    const sep = (trimmed.includes('/') && !trimmed.includes('\\')) ? '/' : '\\';
    const lastSep = Math.max(trimmed.lastIndexOf('\\'), trimmed.lastIndexOf('/'));
    // No separator means scratchDir is a leaf-only path (degenerate); fall back to
    // colocating output with scratch as the v1.0.10 logic did, rather than dropping
    // the ISO at filesystem root.
    if (lastSep < 0) return trimmed + sep + filename;
    const parent = trimmed.substring(0, lastSep);
    // Drive-root edge case ("D:") → emit "D:\filename" to avoid an empty parent
    // collapsing to "\filename" which would resolve to current-drive root.
    if (parent.length === 0 || /^[A-Za-z]:$/.test(parent)) return parent + sep + filename;
    return parent + sep + filename;
}

// When the user picks or types a scratch directory, or toggles Core mode, the output ISO path follows (see
// buildAutoOutputPath) — but only when outputPathIsAuto is true so we never clobber a
// custom value. What is known about the old path goes with it, or its error would block the new one; Step 3 checks
// that one.
function autofillOutputPath() {
    if (!state.outputPathIsAuto) return;
    const next = buildAutoOutputPath();
    if (next === null || next === state.outputPath) return;
    state.outputPath = next;
    state.outputError = '';
    state.outputExists = false;
    state.validatingOutput = false;  // the answer still to come is for the old path
}

// A click needs its mousedown and mouseup on the same element. Leaving an edited field saves it between the two, and a
// render at that moment would replace the control under the mouse and lose the click. So renders wait for the release.
// mouseup can go missing (a <select> popup or a native dialog takes it), hence the other signs that the button is up.
let mouseDown = false;
let renderWaiting = false;
function mouseReleased() {
    if (!mouseDown) return;
    mouseDown = false;
    // The click event follows mouseup in the same task, so the timer runs after it.
    setTimeout(() => { if (renderWaiting) renderStep(); }, 0);
}
window.addEventListener('mousedown', ev => { mouseDown = ev.button === 0; }, true);
window.addEventListener('mouseup', mouseReleased, true);
window.addEventListener('mousemove', ev => { if (!(ev.buttons & 1)) mouseReleased(); }, true);
window.addEventListener('keydown', mouseReleased, true);
window.addEventListener('blur', ev => { if (ev.target === window) mouseReleased(); });

function controlsLike(root, tag, text) {
    return [...root.querySelectorAll(tag)].filter(node => node.textContent === text);
}

// Remembers which control has the focus, and what is typed in it, so a render does not take either away.
function captureFocus(root) {
    const node = document.activeElement;
    if (!node || node === root || !root.contains(node)) return null;
    const isText = node.matches('input[type="text"]');
    return {
        id: node.id,
        tag: node.tagName,
        text: node.textContent,
        nth: controlsLike(root, node.tagName, node.textContent).indexOf(node),
        draft: isText && node.value !== node.committed ? node.value : null,
        selection: isText ? [node.selectionStart, node.selectionEnd, node.selectionDirection] : null,
    };
}

function restoreFocus(root, focus) {
    if (!focus) return;
    const node = focus.id
        ? document.getElementById(focus.id)
        : controlsLike(root, focus.tag, focus.text)[focus.nth];
    if (!node) return;
    if (focus.draft !== null) {
        node.value = focus.draft;
        // The browser fires no change event for a value that a script put there, so leaving the field must save it.
        node.addEventListener('blur', () => {
            if (!swapping && node.value !== node.committed) node.dispatchEvent(new Event('change'));
        });
    }
    node.focus({ preventScroll: true });
    if (focus.selection) node.setSelectionRange(...focus.selection);
}

function renderStep() {
    renderUpdateBadge();
    renderWaiting = mouseDown;
    if (mouseDown) return;

    const root = document.getElementById('content');
    const focus = captureFocus(root);
    // v1.0.9: breadcrumb steps are now <button> elements; query .crumb-btn class.
    // Three gate sources for the disabled state:
    //   (a) forward navigation from source step before canMoveForward is true
    //   (b) Customize step skipped in Core mode (Step 2 doesn't apply)
    //   (c) mid-build navigation locked (state.building) — prevents user from
    //       walking away from the progress screen
    const forwardOk = canMoveForward();
    const buildLocked = state.building;
    document.querySelectorAll('.breadcrumb .crumb-btn').forEach(btn => {
        const target = btn.dataset.step;
        const isActive = target === state.step;
        btn.classList.toggle('active', isActive);
        if (isActive) btn.setAttribute('aria-current', 'step');
        else btn.removeAttribute('aria-current');

        const isForward = STEP_ORDER.indexOf(target) > STEP_ORDER.indexOf(state.step);
        const customizeSkipped = (target === 'customize' && state.coreMode);
        const isGated = (isForward && state.step === 'source' && !forwardOk) || customizeSkipped || buildLocked;
        if (isGated && !isActive) {
            btn.setAttribute('aria-disabled', 'true');
            // describedby points to a real id only for the forward-nav gate (a);
            // buildLocked + customizeSkipped have no describedby (no useful text).
            if (!customizeSkipped && !buildLocked) {
                btn.setAttribute('aria-describedby', 'forward-nav-gate-reason');
            } else {
                btn.removeAttribute('aria-describedby');
            }
        } else {
            btn.removeAttribute('aria-disabled');
            btn.removeAttribute('aria-describedby');
        }
    });
    const content = state.step === 'source' ? renderSourceStep()
        : state.step === 'customize' ? renderCustomizeStep()
        : renderBuildStep();
    swapping = true;
    try { root.replaceChildren(content); } finally { swapping = false; }
    updateNav();
    restoreFocus(root, focus);
}

// v1.0.9: forward-nav predicate. Shared between Next button (canAdvance) and
// the interactive breadcrumb (goToStep, added in Task 3). All four Source & paths
// fields are required on Step 1; once on Step 2 or Step 3 the user reached them
// via canMoveForward and forward-nav from there doesn't re-check (by construction).
function canMoveForward() {
    const sourceFilled  = !!(state.source  && state.source.trim());
    const editionFilled = state.edition !== null;
    const scratchFilled = !!(state.scratchDir && state.scratchDir.trim());
    const outputFilled  = !!(state.outputPath  && state.outputPath.trim());
    const sourceClean   = !state.sourceError && !state.validating;
    const scratchClean  = !state.scratchError && !state.validatingScratch;
    const outputClean   = !state.outputError && !state.validatingOutput;
    return sourceFilled && editionFilled && scratchFilled && outputFilled && sourceClean && scratchClean && outputClean;
}

function updateNav() {
    document.getElementById('back-btn').disabled = state.step === 'source' || state.building;
    document.getElementById('next-btn').disabled = !canAdvance() || state.building;
}

function canAdvance() {
    if (state.step === 'source')    return canMoveForward();
    if (state.step === 'customize') return true;
    return false;
}

// v1.0.9: shared step-navigation entry point. Used by Back/Next buttons and
// interactive breadcrumb. forwardOnly callers (Next + forward breadcrumb)
// pass through canMoveForward; backward callers always succeed.
function goToStep(target, opts) {
    const isForward = STEP_ORDER.indexOf(target) > STEP_ORDER.indexOf(state.step);
    if (isForward && state.step === 'source' && !canMoveForward()) return;
    if (target === 'customize' && state.coreMode) return; // Customize is skipped in Core mode
    state.step = target;
    state.drilledCategory = null;
    if (target === 'build') checkOutputForBuildStep();
    renderStep();
    if (opts && opts.focusSelector) {
        // After render commits, focus the target field for edit-link UX (Task 5).
        const el = document.querySelector(opts.focusSelector);
        if (el && typeof el.focus === 'function') el.focus();
    }
}

const STEP_ORDER = ['source', 'customize', 'build'];

document.getElementById('back-btn').addEventListener('click', () => {
    if (state.step === 'customize') goToStep('source');
    else if (state.step === 'build') goToStep(state.coreMode ? 'source' : 'customize');
});
document.getElementById('next-btn').addEventListener('click', () => {
    if (state.step === 'source') goToStep(state.coreMode ? 'build' : 'customize');
    else if (state.step === 'customize') goToStep('build');
});

// v1.0.9: wire interactive breadcrumb buttons. Click handler guards on
// aria-disabled (the gate state set by renderStep) AND on the click hitting
// the current step (no-op self-click). Both are needed: aria-disabled covers
// the gated forward / customize-skipped / mid-build cases; the same-step
// check covers user clicks on the active button (which is not aria-disabled
// per the .active styling).
document.querySelectorAll('.crumb-btn').forEach(btn => {
    btn.addEventListener('click', () => {
        if (btn.getAttribute('aria-disabled') === 'true') return;
        const target = btn.dataset.step;
        if (target === state.step) return;
        goToStep(target);
    });
});

// v1.0.9: Cards 1-3 of Step 3, used by both idle and building/complete/error
// states. During build, these are read-only history frozen at the values
// they held when the user clicked Build ISO. Edit links are still wired
// but disabled during the build (state.building) so the user can't navigate
// away mid-build.
function renderStep3SummaryCards() {
    const resolved = reconcile();
    const totalApplied = state.catalog.items.filter(i => resolved[i.id].effective === 'apply').length;
    const editionLabel = (state.editions || []).find(e => e.index === state.edition);
    const navLocked = state.building;

    const editLink = (label, target, selector) => el('button', {
        type: 'button',
        class: 'step3-edit-link',
        'aria-label': label,
        disabled: navLocked,
        onclick: () => { if (!navLocked) goToStep(target, { focusSelector: selector }); }
    }, label);

    const pathsCard = el('div', { class: 'step3-card' },
        el('div', { class: 'step3-card-header' },
            el('h4', null, 'Paths'),
            editLink('Edit in Step 1', 'source', '#src-input')
        ),
        el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Source'),      el('span', { class: 'val' }, state.source || '—')),
        el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Edition'),     el('span', { class: 'val' }, editionLabel ? `${editionLabel.name} (index ${editionLabel.index})` : '—')),
        el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Scratch'),     el('span', { class: 'val' }, state.scratchDir || '—')),
        el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Output ISO'),  el('span', { class: 'val' }, state.outputPath || '—'))
    );

    const optionChips = [
        state.unmountSource ? 'Unmount source' : null,
        state.fastBuild ? 'Fast build' : null,
        state.installPostBootCleanup ? 'Post-boot cleanup' : null,
        state.logBuildOutput ? (state.appendLog ? 'Log (append)' : 'Log') : null,
    ].filter(Boolean).join(' · ') || '(none)';
    const modeCard = el('div', { class: 'step3-card' },
        el('div', { class: 'step3-card-header' },
            el('h4', null, 'Build mode'),
            editLink('Edit in Step 1', 'source', '#unmount-source')
        ),
        el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Mode'),    el('span', { class: 'val' }, state.coreMode ? 'Core' : 'Standard')),
        el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Options'), el('span', { class: 'val' }, optionChips)),
        state.coreMode
            ? el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, '.NET 3.5'), el('span', { class: 'val' }, state.enableNet35 ? 'Enabled' : 'Disabled'))
            : null
    );

    const customCard = el('div', { class: 'step3-card' },
        el('div', { class: 'step3-card-header' },
            el('h4', null, 'Customizations'),
            state.coreMode ? null : editLink('Edit in Step 2', 'customize', '#search')  // Core has no Step 2
        ),
        state.coreMode
            ? el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Note'), el('span', { class: 'val' }, "Customizations don't apply to Core builds — Core builds a fixed minimal image."))
            : el('div', { class: 'step3-row' }, el('span', { class: 'lbl' }, 'Applied'), el('span', { class: 'val' }, `${totalApplied} items (out of ${state.catalog.items.length})`)),
        // A load that failed, or has not finished, means these are not the profile's items.
        state.profileStatus && state.profileStatus.kind !== 'success' ? renderProfileStatus() : null
    );

    return [pathsCard, modeCard, customCard];
}

function renderIdleCtaCard() {
    // After a failed cleanup only while the image is still mounted: the next build clears mere leftovers by itself.
    const buildDisabled = state.cleaning || (state.cleanupStatus && state.cleanupStatus.kind === 'error') && state.mountActive || state.updateApplying
        || state.validatingOutput || !!state.outputError;  // as on Step 1
    const buildMode = state.coreMode
        ? (state.fastBuild ? 'Core + Fast build' : 'Core')
        : (state.fastBuild ? 'Standard + Fast build' : 'Standard');
    const estHint = `Estimated 20–40 min for a ${buildMode} build.`;
    return el('div', { class: 'step3-card step3-cta-card' },
        el('p', { class: 'step3-cta-hint' }, estHint),
        state.outputExists ? el('p', { class: 'step3-cta-warning', role: 'status' }, '⚠ The output ISO already exists. This build will replace it.') : null,
        state.outputError ? el('div', { class: 'error', role: 'alert' }, state.outputError) : null,
        el('button', {
            class: 'primary step3-cta-button',
            disabled: buildDisabled,
            onclick: () => {
                if (buildDisabled) return;
                // What the last build and its cleanup left. The launcher can still refuse this one, and then it is still there.
                state.beforeBuild = { mountActive: state.mountActive, leftover: state.leftover, partialIso: state.partialIso, cleanupStatus: state.cleanupStatus };
                state.building = true;
                state.buildError = null;
                state.progress = null;
                state.buildWarnings = [];
                state.canceling = false;
                state.cancelError = '';
                state.cleaning = false;
                state.cleanupStatus = null;
                state.pendingCleanupAfterCancel = false;
                state.mountActive = false;
                state.leftover = false;
                state.partialIso = '';
                renderStep();
                ps({
                    type: 'start-build',
                    payload: {
                        source: state.source,
                        edition: state.edition,
                        scratchDir: state.scratchDir,
                        outputIso: state.outputPath,
                        unmountSource: state.unmountSource,
                        fastBuild: state.fastBuild,
                        installPostBootCleanup: state.installPostBootCleanup,
                        logBuildOutput: state.logBuildOutput,
                        appendLog: state.appendLog,
                        selections: state.selections,
                        coreMode: state.coreMode,
                        enableNet35: state.enableNet35,
                    },
                });
            }
        }, 'Build ISO'),
        el('p', { class: 'step3-cta-footnote' }, 'Output lands at ', el('code', null, state.outputPath || '—'))
    );
}

// The commands that do by hand what tiny11-cancel-cleanup.ps1 does, shown in the in-progress details panel and on the
// cancel/error card. They are one script block, so that `return` stops everything after it, and their order matters:
//   0. Like the script, they take the lock of the builds, or they would pull the hives and the image out from under one
//      that runs, and they leave alone a folder without the marker file the build puts beside its own.
//   1. The build loads the image's registry hives into this PC's HKLM\z* keys, where they stay when the build is killed.
//      While they are loaded, files inside the mount folder are open and DISM cannot unmount the image.
//   2. DISM unmounts while the source folder with the install.wim is still there; without it the mount stays Invalid.
//   3. Nothing is touched while DISM still lists a mount there or in a folder below, where a later build may have had its
//      scratch folder. A mounted Windows image has links that lead to this PC's own
//      C:\Users and C:\ProgramData, and takeown and icacls would change the permissions there. In what is left after
//      the unmount, every link goes before anything recursive runs, in the order of Remove-Tiny11FolderLink
//      (src/Tiny11.Actions.Filesystem.psm1): walk without entering a link, take over a folder that cannot be listed, that
//      one only, and stop if it still cannot be. /SKIPSL and /L are the second line of defense.
//      Windows PowerShell, takeown and icacls stop at 260 characters, which folders of the image pass below the default
//      scratch folder. So all of it goes by a short link to the scratch folder, as in Use-Tiny11ShortPath
//      (src/Tiny11.Hives.psm1). Whoever can change that link decides what is deleted, hence the folder around it, which is
//      created with rights for administrators only. The tools never get the link itself, only the folder below it. A drive
//      letter from subst will not do: takeown refuses it. New-Item can read [ ] in a target as a wildcard, so the link
//      counts only when it leads to the right folder. Without a link, the real path has to do. A whole image can be
//      too deep even so; the scripts then delete it folder by folder, which is too much for a block to paste.
//   4. A build that was killed can leave a short link of its own under ProgramData. It goes as in Remove-Tiny11ShortLink
//      (src/Tiny11.Hives.psm1): only from a folder with the name, owner and rights that a build gives it, first the link
//      and then the folder, never recursively. The link has to lead to one of the two folders, into one, or to the folder
//      around them; any other belongs to another build. What it leads to is mostly gone by now, so its text decides.
//   5. The source folder goes only after the mount folder has gone. A marker goes only after its folder, or a later
//      folder of the user's with that name would count as the build's.
// takeown wants the letter for "yes" of the display language, which choice.exe shows in its prompt. *S-1-5-32-544 is the
// Administrators group, whose name is translated too.
function psQuote(text) {
    // PowerShell also ends a single-quoted string at a typographic quote.
    return "'" + text.replace(/['\u2018-\u201B]/g, '$&$&') + "'";
}
function buildCleanupCommands(mount, source) {
    return [
        '# Copy all of this and paste it into Windows PowerShell, opened with "Run as administrator".',
        '# It stops by itself, with a warning, when it is not safe to go on.',
        '# Only the reg and dism lines may report errors without harm: a registry hive that is not loaded',
        '# ("ERROR: The parameter is incorrect.") and an image that is not mounted need nothing done.',
        '& {',
        `$mount  = ${psQuote(mount)}`,
        `$source = ${psQuote(source)}`,
        '$lock = $null; $held = $false',
        'try {',
        'try { $lock = New-Object Threading.Mutex($false, "Global\\tiny11options-build"); $held = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true } catch { }',
        'if (-not $held) { Write-Warning "STOPPED: a build or a cleanup of tiny11options is running on this PC. Nothing was changed. Wait until it has ended, or cancel it, and paste this again."; return }',
        'foreach ($folder in $mount, $source) {',
        '    if ((Test-Path -LiteralPath $folder) -and -not (Test-Path -LiteralPath "$folder.tiny11" -PathType Leaf)) { Write-Warning "STOPPED: $folder was not created by this version of tiny11options. Nothing was changed. Look into it, and delete it yourself if you do not need it."; return }',
        '}',
        'reg unload HKLM\\zCOMPONENTS',
        'reg unload HKLM\\zDEFAULT',
        'reg unload HKLM\\zNTUSER',
        'reg unload HKLM\\zSOFTWARE',
        'reg unload HKLM\\zSYSTEM',
        'dism /unmount-image "/mountdir:$mount" /discard',
        'dism /cleanup-mountpoints',
        '$plain = { [IO.Path]::GetFullPath("$args".Replace("/", "\\")).TrimEnd("\\") + "\\" }',
        '$ours = @((& $plain $mount), (& $plain $source))',
        'try { $mounted = @(Get-WindowsImage -Mounted -ErrorAction Stop | ForEach-Object { & $plain $_.Path } | Where-Object { $_.StartsWith($ours[0], "OrdinalIgnoreCase") -or $_.StartsWith($ours[1], "OrdinalIgnoreCase") }) }',
        'catch { Write-Warning "STOPPED: DISM does not say what is mounted. Nothing was deleted. Restart the PC and paste this again. $_"; return }',
        'foreach ($at in $mounted) { if ($at -ine $ours[0]) { Write-Warning "STOPPED: DISM still lists an image mounted at $at which belongs to another build. Nothing was deleted. Clean up that build first, and paste this again."; return } }',
        'if ($mounted) { Write-Warning "STOPPED: DISM still lists an image mounted at $mount. Nothing was deleted. Restart the PC and paste this again."; return }',
        "$own = { takeown /F $folder /A; icacls $folder /grant '*S-1-5-32-544:F' }",
        '$list = { try { Get-ChildItem -LiteralPath $folder -Force -ErrorAction Stop } catch { Get-ChildItem -LiteralPath "\\\\?\\$folder" -Force -ErrorAction Stop } }',
        '$root = Get-Item -LiteralPath $mount -Force -ErrorAction SilentlyContinue',
        'if ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) {',
        '    try { if ($root.Attributes -band 1) { $root.Attributes = $root.Attributes -band -bnot 1 }; $root.Delete() }',
        '    catch { Write-Warning "STOPPED: $mount is a link to another folder, and it could not be removed. Nothing was deleted. Restart the PC and paste this again. $_"; return }',
        '}',
        'if (Test-Path -LiteralPath $mount) {',
        '    $at = $mount; $dir = $null; $up = Split-Path -Parent $mount; $leaf = Split-Path -Leaf $mount',
        '    try {',
        '        try {',
        '            $new = Join-Path $env:ProgramData ("t11-" + [guid]::NewGuid().ToString("N").Substring(0, 8))',
        '            if (Test-Path -LiteralPath $new) { throw "taken" }',
        '            $rights = New-Object Security.AccessControl.DirectorySecurity; $rights.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)")',
        '            [IO.Directory]::CreateDirectory($new, $rights) | Out-Null; $dir = $new',
        '            foreach ($target in $up, [WildcardPattern]::Escape($up)) {',
        '                if ($at -ne $mount) { break }',
        '                try { New-Item -ItemType Junction -Path "$dir\\l" -Target $target -ErrorAction Stop | Out-Null } catch { }',
        '                $leads = @((Get-Item -LiteralPath "$dir\\l" -Force -ErrorAction SilentlyContinue).Target)[0] -replace "^\\\\(\\?\\?|\\\\\\?)\\\\", ""',
        '                if ($leads -and (& $plain $leads) -ieq (& $plain $up) -and (Test-Path -LiteralPath "$dir\\l\\$leaf")) { $at = "$dir\\l\\$leaf" } else { Get-ChildItem -LiteralPath $dir -Force | ForEach-Object { $_.Delete() } }',
        '            }',
        '        } catch { }',
        '        $folders = New-Object System.Collections.Stack; $folders.Push($at)',
        '        while ($folders.Count) {',
        '            $folder = $folders.Pop()',
        '            try { $items = @(. $list) } catch { . $own; $items = @(. $list) }',
        '            foreach ($i in $items) {',
        '                $isFolder = $i -is [IO.DirectoryInfo]; $path = $i.FullName.Replace("\\\\?\\", "")',
        '                if (($i.Attributes -band [IO.FileAttributes]::ReparsePoint) -and ($isFolder -or $i.LinkType -eq "SymbolicLink")) {',
        '                    try { $i.Delete() } catch { . $own; if ($i.Attributes -band 1) { $i.Attributes = $i.Attributes -band -bnot 1 }; $i.Delete() }',
        '                } elseif ($path.Length + 12 * $isFolder -ge 260) {',
        '                    Write-Warning "STOPPED: a path in $mount is too long for these commands. $source was kept. The cleanup button in tiny11options can delete both, and so can the next build with the same scratch folder."; return',
        '                } elseif ($isFolder) { $folders.Push($path) }',
        '            }',
        '        }',
        "        $yes = if (((cmd /d /c 'choice <nul 2>nul') -join ' ') -match '\\[(\\w),') { $Matches[1] } else { 'Y' }",
        '        takeown /F $at /A /R /SKIPSL /D $yes',
        "        icacls $at /grant '*S-1-5-32-544:F' /T /C /L",
        '        Remove-Item -LiteralPath $at -Recurse -Force -ErrorAction SilentlyContinue',
        '    } catch { Write-Warning "STOPPED: $($folder.Replace($at, $mount)) may hold a link to a folder of this PC, and it could not be checked or removed. Nothing else was deleted. Restart the PC and paste this again. $_"; return',
        '    } finally { if ($dir) { Get-ChildItem -LiteralPath $dir -Force | ForEach-Object { $_.Delete() }; [IO.Directory]::Delete($dir) } }',
        '}',
        'if (Test-Path -LiteralPath $mount) { Write-Warning "STOPPED: $mount is still in use. $source was kept, because DISM may need it. Restart the PC and paste this again."; return }',
        '$around = foreach ($folder in $mount, $source) { & $plain (Split-Path -Parent $folder) }',
        'foreach ($old in Get-ChildItem -LiteralPath $env:ProgramData -Directory -Force -ErrorAction SilentlyContinue) {',
        '    try {',
        '        if ($old.Name -notmatch "^t11-[0-9a-f]{8}$" -or ($old.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }',
        '        $acl = $old.GetAccessControl([Security.AccessControl.AccessControlSections]"Owner, Access"); $sid = [Security.Principal.SecurityIdentifier]',
        '        if (-not $acl.AreAccessRulesProtected -or $acl.GetOwner($sid).Value -ne "S-1-5-32-544") { continue }',
        '        if ($acl.GetAccessRules($true, $true, $sid) | Where-Object { $_.IdentityReference.Value -notin "S-1-5-32-544", "S-1-5-18" }) { continue }',
        '        $link = Get-Item -LiteralPath "$($old.FullName)\\l" -Force -ErrorAction SilentlyContinue',
        '        if (-not ($link.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }',
        '        $leads = & $plain (@($link.Target)[0] -replace "^\\\\(\\?\\?|\\\\\\?)\\\\", "")',
        '        if ($leads -notin $around -and -not $leads.StartsWith($ours[0], "OrdinalIgnoreCase") -and -not $leads.StartsWith($ours[1], "OrdinalIgnoreCase")) { continue }',
        '    } catch { continue }',
        '    try { $link.Delete(); [IO.Directory]::Delete($old.FullName) } catch { Write-Warning "$($old.FullName), which a build left, could not be removed. $_" }',
        '}',
        'if (Test-Path -LiteralPath "$mount.tiny11") { Remove-Item -LiteralPath "$mount.tiny11" -Force }',
        'if (Test-Path -LiteralPath $source) { Remove-Item -LiteralPath $source -Recurse -Force }',
        'if (Test-Path -LiteralPath $source) { Write-Warning "$source could not be deleted completely. Restart the PC and paste this again."; return }',
        'if (Test-Path -LiteralPath "$source.tiny11") { Remove-Item -LiteralPath "$source.tiny11" -Force }',
        '"Cleanup complete."',
        '} finally { if ($held) { $lock.ReleaseMutex() }; if ($lock) { $lock.Dispose() } }',
        '}',
    ];
}

// Cleanup spinner flow (2026-05-11): centralised dispatch. Sets the in-flight
// flag, primes the cleanupStatus row, navigates to Step 3 (renderBuild), then
// asks the launcher to spawn the cleanup script. The status row + Build ISO
// disable wiring lives in renderBuildStep / renderInlineCleanupStatus.
function startCleanupFlow() {
    if (!state.mountDir || !state.sourceDir) return;
    state.cleaning = true;
    state.cleanupStatus = { kind: 'progress', message: 'Starting cleanup…' };
    state.building = false;
    state.buildError = null;
    // state.completed stays: a retry of the cleanup after a finished build must not take its "Build complete" card away.
    state.step = 'build';
    renderStep();
    ps({ type: 'start-cleanup', payload: { mountDir: state.mountDir, sourceDir: state.sourceDir, outputIso: state.lastBuiltIso } });
}

// Leaves the result of the last build, so another one can start.
function backToBuild() {
    // The cleanup after a finished build is optional, and this is the user's no.
    if (state.completed) state.leftover = false;
    state.partialIso = '';
    state.buildError = null;
    state.completed = null;
    state.openFolderError = '';
    // A failed cleanup keeps Build ISO disabled. That is right while the image is still mounted, but not after a
    // finished build, where only leftover folders remain.
    if (!state.mountActive && !state.cleaning) state.cleanupStatus = null;
    checkOutputForBuildStep();
    renderStep();
}

// Two-step flow for mid-build "Cancel build & clean up": send cancel-build now,
// arm pendingCleanupAfterCancel so the build-error handler chains start-cleanup
// once the build subprocess has actually torn down (releasing DISM locks on
// the mount). Without this two-step, the cleanup script races a live DISM
// session and silently fails to delete the locked mount dir.
function cancelBuildAndCleanup() {
    if (state.canceling || state.cleaning || state.pendingCleanupAfterCancel) return;
    state.canceling = true;
    state.cancelError = '';
    state.cleaning = true;
    state.pendingCleanupAfterCancel = true;
    state.cleanupStatus = { kind: 'progress', message: 'Canceling build…' };
    renderStep();
    ps({ type: 'cancel-build', payload: {} });
}

function cancelBuild() {
    state.canceling = true;
    state.cancelError = '';
    renderStep();
    ps({ type: 'cancel-build', payload: {} });
}

function renderBuildWarnings() {
    const warnings = state.buildWarnings;
    if (warnings.length === 0) return null;
    return el('div', { class: 'build-warnings' },
        el('p', null, warnings.length === 1 ? 'The build gave a warning:' : `The build gave ${warnings.length} warnings:`),
        el('ul', null, warnings.map(text => el('li', null, text)))
    );
}

function renderPartialIso() {
    if (!state.partialIso) return null;
    return el('p', { class: 'log-hint' }, 'An incomplete ISO is still there, and can take up several gigabytes. You can delete it: ', el('code', null, state.partialIso));
}

// Recipe-only block (no button, no status) used in the in-progress details
// panel. The auto-cleanup button was removed from this context because:
//   1. renderProgressCard re-runs on every build-progress marker, so a status
//      line that toggles state.mountActive=false on cleanup-complete would
//      cause the whole block (including the success line) to vanish.
//   2. Clicking cleanup mid-build races the live DISM mount — the script's
//      Remove-Item silently fails because files are locked by the build PS
//      subprocess. The new "Cancel build & clean up" button in renderProgressCard
//      drives the cancel-then-cleanup chain instead.
function renderCleanupRecipe() {
    if (!state.mountActive) return null;
    const mount  = state.mountDir  || '';
    const source = state.sourceDir || '';
    if (!mount || !source) return null;
    const cmds = buildCleanupCommands(mount, source);
    return el('div', { class: 'core-cleanup' },
        el('p', { class: 'core-cleanup-intro' },
            '⚠ install.wim is currently mounted at the path below. If something goes wrong, click "Cancel build & clean up" above (preferred). If the build has ended without cleaning up, run these commands in an elevated PowerShell window. They change nothing while a build is running:'
        ),
        el('pre', { class: 'cleanup-cmd' }, cmds.join('\n'))
    );
}

// Cleanup section for the build-error / build-canceled screen. Has a button
// that triggers startCleanupFlow (which navigates to Step 3 + dispatches the
// PS script). Status is rendered in Step 3, not here — the user follows the
// spinner there.
function renderCleanupBlock() {
    if (!state.mountActive && !state.leftover) return null;
    const mount  = state.mountDir  || '';
    const source = state.sourceDir || '';
    if (!mount || !source) return null;

    const cmds = buildCleanupCommands(mount, source);
    const tooltip = 'Runs the cleanup commands below automatically. WARNING: dism /cleanup-mountpoints clears the system-wide DISM mount-point cache — only click this if no other DISM operations are running on this machine.';

    const cleanupButton = el('button', {
        class: 'cleanup-warn-button',
        title: tooltip,
        disabled: state.cleaning,
        onclick: () => { if (!state.cleaning) startCleanupFlow(); },
    }, '⚠ Run cleanup automatically');

    return el('div', { class: 'core-cleanup' },
        el('p', { class: 'core-cleanup-intro' },
            (state.mountActive
                ? '⚠ install.wim is currently mounted at the path below. '
                : '⚠ The build left its work folders in the scratch directory, where they can take up several gigabytes. ')
            + 'Click the button to run cleanup automatically (you will be returned to the Build step where a spinner tracks progress), or run the commands in an elevated PowerShell window manually:'
        ),
        cleanupButton,
        el('p', { style: 'margin-top: 12px; font-size: 0.9em;' }, 'Manual fallback (run in elevated PowerShell):'),
        el('pre', { class: 'cleanup-cmd' }, cmds.join('\n'))
    );
}

// Inline cleanup-status row rendered at the top of renderBuildStep when a
// cleanup is in flight, just succeeded, or just failed. Three visual states:
//   - progress: spinner + message
//   - success:  green ✓ + message
//   - error:    red ✗ + message + "Retry cleanup" button
function renderInlineCleanupStatus() {
    const s = state.cleanupStatus;
    if (!s) return null;
    if (s.kind === 'progress') {
        return el('div', { class: 'cleanup-inline-status cleanup-inline-progress' },
            el('span', { class: 'wizard-spinner' }),
            el('span', { class: 'cleanup-inline-message' }, s.message)
        );
    }
    if (s.kind === 'success') {
        return el('div', { class: 'cleanup-inline-status cleanup-inline-success' },
            el('span', { class: 'cleanup-inline-glyph' }, '✓'),
            el('span', { class: 'cleanup-inline-message' }, s.message)
        );
    }
    return el('div', { class: 'cleanup-inline-status cleanup-inline-error' },
        el('span', { class: 'cleanup-inline-glyph' }, '✗'),
        el('span', { class: 'cleanup-inline-message' }, 'Cleanup failed: ' + s.message),
        el('button', {
            class: 'cleanup-retry-link',
            onclick: () => { if (!state.cleaning) startCleanupFlow(); }
        }, 'Retry cleanup')
    );
}

function renderProgressCard() {
    const p = state.progress || {};
    const progressBar = el('progress', { max: 100, value: p.percent || 0 });

    const editionEntry = (state.editions || []).find(e => e.index === state.edition);
    const editionLabel = editionEntry
        ? `${editionEntry.name} (index ${editionEntry.index})`
        : (state.edition !== null ? `index ${state.edition}` : '—');
    const buildMode = state.coreMode
        ? (state.fastBuild
            ? 'Core, fast build: about 15–30 minutes faster, a little larger ISO'
            : 'Core: smallest ISO, slowest build')
        : state.fastBuild
            ? 'Fast build: ISO usually 7–8 GB'
            : 'Standard: ISO about 2 GB smaller';
    const resolved = reconcile();
    const appliedItems = state.catalog.items.filter(i => resolved[i.id].effective === 'apply');

    const detailsInner = state.coreMode
        ? [
            el('dl', { class: 'build-details-summary' },
                el('dt', null, 'Edition'),    el('dd', null, editionLabel),
                el('dt', null, 'Build mode'), el('dd', null, buildMode),
                el('dt', null, 'Output ISO'), el('dd', null, state.outputPath || '—')
            ),
            renderCleanupRecipe(),
          ]
        : [
            el('dl', { class: 'build-details-summary' },
                el('dt', null, 'Edition'),    el('dd', null, editionLabel),
                el('dt', null, 'Build mode'), el('dd', null, buildMode),
                el('dt', null, 'Output ISO'), el('dd', null, state.outputPath || '—')
            ),
            el('h3', null, `Items being removed (${appliedItems.length}):`),
            el('ul', { class: 'build-details-items' },
                appliedItems.map(it => el('li', null, it.displayName))
            ),
            renderCleanupRecipe(),
          ];

    return el('div', { class: 'step3-card step3-card--progress' },
        el('h2', null, 'Building tiny11 image...'),
        progressBar,
        el('p', null, `Phase: ${p.phase || '—'}`),
        el('p', null, `Step: ${p.step || '—'}`),
        el('div', { class: 'row cancel-row' },
            el('button', { disabled: state.canceling, onclick: cancelBuild }, 'Cancel build'),
            el('button', {
                disabled: state.canceling || state.cleaning,
                title: 'Cancel the in-progress build and then automatically delete the folders it made in the scratch directory.',
                onclick: cancelBuildAndCleanup
            }, 'Cancel build & clean up'),
        ),
        state.cancelError ? el('div', { class: 'error', role: 'alert' }, state.cancelError) : null,
        el('details', {
            class: 'build-details',
            open: state.buildDetailsOpen,
            ontoggle: ev => { state.buildDetailsOpen = ev.target.open; }
        },
            el('summary', null, 'Show build details'),
            ...detailsInner
        )
    );
}

// Build-complete cleanup block. Simpler styling than renderCleanupBlock (no
// warning border) since the operation is safe by this point: install.wim is
// unmounted, the scratch subdirs are inert leftovers from the build, and the
// output ISO is the user's deliverable. Note explicitly tells the user the
// ISO is preserved; the PS script also enforces this as a script-side guard.
function renderCompletionCleanupBlock() {
    const mount  = state.mountDir  || '';
    const source = state.sourceDir || '';
    // A Standard build clears its folders itself. The block stays after a cleanup, for its result.
    if (!mount || !source || (!state.leftover && !state.cleanupStatus)) return null;

    const tooltip = 'Deletes the temporary directories created during the build. The output ISO at the path above is preserved -- the script refuses to run if the ISO falls inside one of the cleanup targets.';

    const cleanupButton = el('button', {
        class: 'cleanup-button',
        title: tooltip,
        // v1.0.8 audit WARNING ui B3: use state.cleaning instead of the dead
        // state.cleanupRequested latch (never declared in state initializer;
        // never reset). state.cleaning is already managed by the cleanup flow.
        disabled: state.cleaning || !state.leftover,
        style: 'padding: 8px 16px; border-radius: 4px; cursor: ' + (state.cleaning || !state.leftover ? 'not-allowed' : 'pointer') + ';' + (state.cleaning || !state.leftover ? ' opacity: 0.55;' : ''),
        onclick: () => {
            if (state.cleaning) return;
            state.cleaning = true;
            state.cleanupStatus = { kind: 'progress', message: 'Starting cleanup...' };
            ps({ type: 'start-cleanup', payload: {
                mountDir: mount,
                sourceDir: source,
                outputIso: state.lastBuiltIso,
            } });
            renderStep();
        },
    }, 'Clean up scratch directory');

    let statusEl = null;
    if (state.cleanupStatus) {
        // v1.0.8 audit WARNING ui B7: reuse theme-aware CSS classes instead
        // of duplicating colors with hardcoded hex. Layout-only properties
        // (margin-top, font-family, font-size) remain inline; colors and
        // font-weight come from .cleanup-status-success/-error (style.css).
        if (state.cleanupStatus.kind === 'progress') {
            statusEl = el('div', { class: 'cleanup-status', style: 'margin-top: 10px; font-family: monospace; font-size: 0.9em;' }, state.cleanupStatus.message);
        } else if (state.cleanupStatus.kind === 'success') {
            statusEl = el('div', { class: 'cleanup-status cleanup-status-success', style: 'margin-top: 10px; font-family: monospace; font-size: 0.9em;' }, '✓ ' + state.cleanupStatus.message);
        } else {
            statusEl = el('div', { class: 'cleanup-status cleanup-status-error', style: 'margin-top: 10px; font-family: monospace; font-size: 0.9em;' }, '✗ Cleanup failed: ' + state.cleanupStatus.message);
        }
    }

    return el('div', { class: 'completion-cleanup' },
        el('p', { style: 'margin: 0 0 8px 0;' },
            'Optional: remove temporary scratch directories used during the build. The output ISO at ',
            el('code', null, state.lastBuiltIso),
            ' will NOT be touched -- only the work subdirectories under the scratch root.'
        ),
        cleanupButton,
        statusEl
    );
}

function renderCompleteCard() {
    const c = state.completed;
    return el('div', { class: 'step3-card step3-card--complete' },
        el('h2', null, 'Build complete'),
        el('p', null, `Output: ${c.outputPath}`),
        el('div', { class: 'row' },
            el('button', { onclick: () => {
                state.openFolderError = '';
                renderStep();
                ps({ type: 'open-folder', payload: { path: c.outputPath } });
            } }, 'Open output folder'),
            el('button', { onclick: backToBuild }, 'Back to build'),
            el('button', { onclick: () => ps({ type: 'close', payload: {} }) }, 'Close')
        ),
        state.openFolderError ? el('div', { class: 'error', role: 'alert' }, state.openFolderError) : null,
        renderBuildWarnings(),
        renderCompletionCleanupBlock()
    );
}

function renderErrorCard() {
    const e = state.buildError;
    const cleanupBlock = renderCleanupBlock();
    const children = [
        el('h2', null, e.wasCanceled ? 'Build canceled' : 'Build failed'),
    ];
    if (!e.wasCanceled && e.message) {
        children.push(el('p', null, e.message));
    }
    if (e.logPath) {
        children.push(el('p', { class: 'log-hint' }, 'Full build log: ', el('code', null, e.logPath)));
    }
    children.push(renderPartialIso());
    children.push(renderBuildWarnings());
    if (cleanupBlock) children.push(cleanupBlock);
    children.push(el('div', { class: 'row' },
        el('button', { onclick: backToBuild }, 'Back to build'),
        el('button', { onclick: () => ps({ type: 'close', payload: {} }) }, 'Close')
    ));
    return el('div', { class: 'step3-card error' }, ...children);
}

function renderBuildStep() {
    const banner = renderInlineCleanupStatus();
    const [pathsCard, modeCard, customCard] = renderStep3SummaryCards();

    let card4;
    let leftover = null;
    let partialIso = null;
    if (state.building) {
        card4 = renderProgressCard();
    } else if (state.completed) {
        card4 = renderCompleteCard();
    } else if (state.buildError) {
        card4 = renderErrorCard();
    } else {
        card4 = renderIdleCtaCard();
        partialIso = renderPartialIso();  // "Cancel build & clean up" comes here, and not to the card of the canceled build
        // Still offered here while the last build's image is mounted, for a user who went back or whose cleanup failed.
        if (!state.cleaning) leftover = renderCleanupBlock();
    }

    return el('section', { class: 'build step3-stack' },
        banner,
        partialIso,
        pathsCard,
        modeCard,
        customCard,
        card4,
        leftover
    );
}

// state.selections names every catalog item from boot on: the build applies the default of an item it does not find there,
// so the page must never show or send an incomplete list.
function resetSelections() {
    state.selections = Object.fromEntries(state.catalog.items.map(it => [it.id, it.default]));
}

function reconcile() {
    const pinnedBy = {};
    state.catalog.items.forEach(it => {
        if (state.selections[it.id] === 'skip') {
            (it.runtimeDepsOn || []).forEach(dep => {
                if (!pinnedBy[dep]) pinnedBy[dep] = [];
                pinnedBy[dep].push(it.id);
            });
        }
    });
    const resolved = {};
    state.catalog.items.forEach(it => {
        const locked = !!pinnedBy[it.id];
        resolved[it.id] = {
            user: state.selections[it.id],
            effective: locked ? 'skip' : state.selections[it.id],
            locked,
            lockedBy: pinnedBy[it.id] || [],
        };
    });
    return resolved;
}

// Smart bulk-select button. Acts on the visible items passed in, skipping any locked ones.
// Label flips between "Check all" and "Uncheck all" depending on whether every unlocked item
// in the visible set is already 'apply'.
function bulkSelectButton(items, resolved) {
    const unlocked = items.filter(it => !resolved[it.id].locked);
    const allChecked = unlocked.length > 0 && unlocked.every(it => state.selections[it.id] === 'apply');
    const label = allChecked ? 'Uncheck all' : 'Check all';
    const target = allChecked ? 'skip' : 'apply';
    return el('button', {
        id: 'bulk-select',
        disabled: unlocked.length === 0,
        onclick: () => {
            unlocked.forEach(it => state.selections[it.id] = target);
            state.profileStatus = null;
            renderStep();
        }
    }, label);
}

// One catalog item. The label makes the whole row a click target, and the checkbox keeps its own keyboard handling.
function renderItemRow(it, r, badge) {
    return el('li', { class: r.locked ? 'locked' : 'clickable' },
        el('label', { class: 'item-row' },
            el('input', {
                id: `item-${it.id}`,
                type: 'checkbox',
                checked: r.effective === 'apply',
                disabled: r.locked,
                // Without these, the name read out would be all the text in the row.
                'aria-labelledby': `item-name-${it.id}`,
                'aria-describedby': `item-desc-${it.id}`,
                onchange: ev => {
                    state.selections[it.id] = ev.target.checked ? 'apply' : 'skip';
                    state.profileStatus = null;
                    renderStep();
                }
            }),
            el('span', { id: `item-name-${it.id}`, class: 'item-name' }, it.displayName),
            badge,
            el('span', { id: `item-desc-${it.id}`, class: 'item-desc' }, it.description),
            r.locked ? el('span', { class: 'lock' }, `🔒 Locked — kept because: ${r.lockedBy.join(', ')}`) : null
        )
    );
}

function renderProfileStatus() {
    const s = state.profileStatus;
    if (!s) return null;
    return s.kind === 'error'
        ? el('div', { class: 'error', role: 'alert' }, s.message)
        : el('div', { class: 'profile-status', role: 'status' }, s.message);
}

function countsByCategory(resolved) {
    const out = {};
    state.catalog.categories.forEach(c => {
        const items = state.catalog.items.filter(i => i.category === c.id);
        out[c.id] = {
            applied: items.filter(i => resolved[i.id].effective === 'apply').length,
            total: items.length
        };
    });
    return out;
}

function renderCustomizeStep() {
    const resolved = reconcile();
    if (state.drilledCategory) return renderDrillin(state.drilledCategory, resolved);

    const term = (state.search || '').trim().toLowerCase();
    if (term) return renderSearchResults(term, resolved);

    const counts = countsByCategory(resolved);
    const totalApplied = state.catalog.items.filter(i => resolved[i.id].effective === 'apply').length;

    const cards = state.catalog.categories.map(c => {
        const cnt = counts[c.id];
        const indicator = cnt.applied === cnt.total ? '[✓]' : cnt.applied === 0 ? '[ ]' : '[~]';
        return el('div', {
            class: 'card',
            data: { cat: c.id },
            tabindex: '0',
            role: 'button',
            onclick: () => { state.drilledCategory = c.id; renderStep(); },
            onkeydown: (ev) => {
                // v1.0.8 audit WARNING ui B1: Enter/Space activates focused card.
                if (ev.key === 'Enter' || ev.key === ' ') {
                    ev.preventDefault();
                    state.drilledCategory = c.id;
                    renderStep();
                }
            }
        },
            el('h3', null, c.displayName),
            el('p',  null, c.description),
            el('span', { class: 'cat-count' }, `${indicator} ${cnt.applied}/${cnt.total}`)
        );
    });

    return el('section', { class: 'customize' },
        el('div', { class: 'row' },
            el('input', {
                id: 'search', type: 'text', value: state.search || '',
                placeholder: 'Search across all items...', 'aria-label': 'Search across all items',
                oninput: ev => { state.search = ev.target.value; renderStep(); },
                onkeydown: ev => { if (ev.key === 'Escape') { state.search = ''; renderStep(); } }
            }),
            el('span', { class: 'counter' }, `Items applied: ${totalApplied}/${state.catalog.items.length}`)
        ),
        el('div', { class: 'row' },
            el('button', { onclick: () => {
                pendingSaveProfileSelections = JSON.parse(JSON.stringify(state.selections));
                ps({ type: 'browse-save-file', payload: { context: 'profile-save', title: 'Save profile as...', filter: 'JSON|*.json', defaultName: 'profile.json' } });
            } }, 'Save profile...'),
            el('button', { onclick: () => ps({ type: 'browse-file', payload: { context: 'profile-load', title: 'Load profile...', filter: 'JSON|*.json|All files|*.*' } }) }, 'Load profile...'),
            el('button', { onclick: () => { resetSelections(); state.profileStatus = null; renderStep(); } }, 'Reset to defaults')
        ),
        renderProfileStatus(),
        el('div', { class: 'card-grid' }, cards)
    );
}

function renderSearchResults(term, resolved) {
    const matchingItems = state.catalog.items.filter(it =>
        (it.displayName + ' ' + (it.description || '')).toLowerCase().includes(term)
    );
    const totalApplied = matchingItems.filter(it => resolved[it.id].effective === 'apply').length;

    const itemElements = matchingItems.map(it => {
        const cat = state.catalog.categories.find(c => c.id === it.category);
        return renderItemRow(it, resolved[it.id], el('span', { class: 'cat-badge' }, cat ? cat.displayName : it.category));
    });

    return el('section', { class: 'customize' },
        el('div', { class: 'sticky-header' },
            el('div', { class: 'row' },
                el('input', {
                    id: 'search', type: 'text', value: state.search || '',
                    placeholder: 'Search across all items...', 'aria-label': 'Search across all items',
                    oninput: ev => { state.search = ev.target.value; renderStep(); },
                    onkeydown: ev => { if (ev.key === 'Escape') { state.search = ''; renderStep(); } }
                }),
                el('span', { class: 'counter' }, `Items matching: ${matchingItems.length} (${totalApplied} applied)`)
            ),
            el('div', { class: 'row' },
                el('button', { onclick: () => { state.search = ''; renderStep(); } }, '< Back to categories'),
                bulkSelectButton(matchingItems, resolved),
                el('button', { onclick: () => {
                    pendingSaveProfileSelections = JSON.parse(JSON.stringify(state.selections));
                    ps({ type: 'browse-save-file', payload: { context: 'profile-save', title: 'Save profile as...', filter: 'JSON|*.json', defaultName: 'profile.json' } });
                } }, 'Save profile...'),
                el('button', { onclick: () => ps({ type: 'browse-file', payload: { context: 'profile-load', title: 'Load profile...', filter: 'JSON|*.json|All files|*.*' } }) }, 'Load profile...'),
                el('button', { onclick: () => { resetSelections(); state.profileStatus = null; renderStep(); } }, 'Reset to defaults')
            ),
            renderProfileStatus()
        ),
        matchingItems.length === 0
            ? el('p', { class: 'hint' }, `No items match "${state.search}".`)
            : el('ul', { class: 'item-list' }, itemElements)
    );
}

function renderDrillin(catId, resolved) {
    const cat = state.catalog.categories.find(c => c.id === catId);
    const items = state.catalog.items.filter(i => i.category === catId);

    const itemElements = items.map(it => renderItemRow(it, resolved[it.id]));

    return el('section', { class: 'drill' },
        el('div', { class: 'sticky-header' },
            el('div', { class: 'row' },
                el('button', {
                    onclick: () => { state.drilledCategory = null; renderStep(); }
                }, '< Back to categories'),
                bulkSelectButton(items, resolved)
            ),
            el('h2', null, cat.displayName)
        ),
        el('ul', { class: 'item-list' }, itemElements)
    );
}

function renderSourceStep() {
    const editionsOptions = (state.editions || []).map(e =>
        el('option', { value: e.index, selected: state.edition === e.index }, `${e.name} (index ${e.index})`)
    );

    const errorBanner = el('div', { id: 'src-error', class: 'error-slot', role: 'alert' }, state.sourceError || null);

    const fastBuildHint = state.coreMode
        ? 'Builds about 15–30 minutes faster. The finished ISO is a little larger and still holds ' +
          'only the edition you chose. Good for testing in a virtual machine.'
        : 'Builds about 25–40 minutes faster. The finished ISO is about 2 GB larger, usually 7–8 GB. ' +
          'The Windows you install works the same. Good for testing in a virtual machine. ' +
          'Fast build changes only the edition you choose: every other edition in the ISO keeps all its apps.';

    // Core drawer (renders only when coreMode is on; expands inside right column).
    const coreDrawer = state.coreMode
        ? el('div', { class: 'core-drawer' },
            el('p', { class: 'core-drawer-warning' },
                'tiny11 Core builds a smaller image, but the output is not serviceable: ' +
                'no Windows Updates, adding languages, or enabling Windows features after install. ' +
                'Suitable for VM testing or temporary dev environments — not a daily-driver.'),
            el('p', { class: 'hint' },
                'A scheduled task in the installed Windows keeps Windows Update disabled. It runs every minute as SYSTEM, ' +
                'and is installed even when "Install post-boot cleanup task" is unchecked.'),
            el('label', { class: 'checkbox-label' },
                el('input', {
                    id: 'enable-net35', type: 'checkbox',
                    checked: state.enableNet35,
                    onchange: e => { state.enableNet35 = e.target.checked; }
                }),
                'Enable .NET 3.5 (legacy app compatibility)'
            ),
            el('p', { class: 'hint' },
                '.NET 3.5 must be enabled at build time — cannot be added after install. Adds ~100 MB.'
            ))
        : null;

    // Left column: Source & paths card.
    const leftCard = el('div', { class: 'step1-card' },
        el('div', { class: 'step1-card-header' },
            el('h4', null, 'Source & paths'),
            el('span', { class: 'required-notice' },
                'Fields marked with ',
                el('span', { class: 'req-asterisk', 'aria-hidden': 'true' }, '*'),
                ' are required'
            )
        ),

        el('label', { for: 'src-input' }, 'Windows 11 ISO/DVD ', el('span', { class: 'req-asterisk', 'aria-hidden': 'true' }, '*')),
        el('div', { class: 'row' },
            el('input', {
                id: 'src-input', type: 'text', value: state.source || '',
                'aria-required': 'true',
                placeholder: 'ISO or drive letter where Windows 11 media is located (ex - E: or C:\\path\\win11.iso)',
                onchange: e => setSource(e.target.value)
            }),
            el('button', { id: 'src-browse', onclick: () => ps({ type: 'browse-file', payload: { context: 'source', title: 'Select Win11 ISO', filter: 'ISO files|*.iso|All files|*.*' } }) }, 'Browse...')
        ),
        errorBanner,

        el('label', { for: 'edition-select' }, 'Edition ', el('span', { class: 'req-asterisk', 'aria-hidden': 'true' }, '*')),
        el('div', { class: 'row' },
            el('select', {
                id: 'edition-select',
                'aria-required': 'true',
                disabled: !state.editions,
                onchange: e => { state.edition = parseInt(e.target.value, 10); updateNav(); renderStep(); }
            }, editionsOptions),
            el('button', { class: 'browse-spacer', 'aria-hidden': 'true', tabindex: '-1' }, 'Browse...')
        ),
        el('div', { class: 'iso-status-line', role: 'status', 'aria-live': 'polite' },
            el('span', { class: 'iso-status-label' }, 'ISO/DVD state: '),
            state.validating ? el('span', { class: 'wizard-spinner', 'aria-hidden': 'true' }) : null,
            el('span', { id: 'iso-status-text', class: 'iso-status-value' }, computeIsoStatusText())
        ),
        // v1.0.10: visual spacer so Edition's bottom-gap matches the reserved
        // .error-slot beneath Source / Scratch / Output. Edition has no error
        // surface of its own (the select is gated by ISO validation), so this
        // empty div just preserves column rhythm.
        el('div', { class: 'edition-spacer', 'aria-hidden': 'true' }),

        el('label', { for: 'scratch-input' }, 'Scratch directory ', el('span', { class: 'req-asterisk', 'aria-hidden': 'true' }, '*')),
        el('div', { class: 'row' },
            el('input', {
                id: 'scratch-input', type: 'text', value: state.scratchDir || '',
                'aria-required': 'true',
                placeholder: 'Required. Pre-filled with an auto-generated path you can replace.',
                onchange: e => {
                    const val = (e.target.value || '').trim();
                    if (val === '' && window.__autoScratchPath) {
                        // Auto-restore: empty field -> default. No validation needed (boot path is trusted).
                        state.scratchDir = window.__autoScratchPath;
                        state.scratchError = '';
                        state.validatingScratch = false;  // a check still running is for the path just cleared
                        autofillOutputPath();
                        renderStep();
                        return;
                    }
                    state.scratchDir = val;
                    state.scratchError = '';  // clear prior error while validating
                    autofillOutputPath();
                    dispatchScratchValidation(val);
                    renderStep();
                }
            }),
            el('button', { onclick: () => ps({ type: 'browse-folder', payload: { context: 'scratch', title: 'Select scratch directory' } }) }, 'Browse...')
        ),
        el('div', { class: 'error-slot', role: 'alert' }, state.scratchError || null),

        el('label', { for: 'out-input' }, 'Output ISO ', el('span', { class: 'req-asterisk', 'aria-hidden': 'true' }, '*')),
        el('div', { class: 'row' },
            el('input', {
                id: 'out-input', type: 'text', value: state.outputPath || '',
                'aria-required': 'true',
                onchange: e => {
                    const val = (e.target.value || '').trim();
                    state.outputPath = val;
                    state.outputPathIsAuto = false;
                    state.outputError = '';
                    dispatchOutputValidation(val);
                    renderStep();
                }
            }),
            el('button', { onclick: () => ps({ type: 'browse-save-file', payload: { context: 'output', title: 'Save tiny11 ISO as...', filter: 'ISO files|*.iso|All files|*.*', defaultName: state.coreMode ? 'tiny11core.iso' : 'tiny11.iso' } }) }, 'Browse...')
        ),
        el('div', { class: 'error-slot', role: 'alert' }, state.outputError || null)
    );

    // Right column: Build options card.
    const rightCard = el('div', { class: 'step1-card' },
        el('h4', null, 'Build options'),

        el('label', { class: 'checkbox-label' },
            el('input', {
                id: 'unmount-source', type: 'checkbox',
                checked: state.unmountSource,
                onchange: e => state.unmountSource = e.target.checked
            }),
            'Unmount source ISO/DVD when build finishes'
        ),

        el('label', { class: 'checkbox-label' },
            el('input', {
                id: 'fast-build', type: 'checkbox',
                checked: state.fastBuild,
                onchange: e => state.fastBuild = e.target.checked
            }),
            'Fast build (skip recovery compression)'
        ),
        el('p', { class: 'hint' }, fastBuildHint),

        el('label', { class: 'checkbox-label' },
            el('input', {
                id: 'install-post-boot-cleanup', type: 'checkbox',
                checked: state.installPostBootCleanup,
                onchange: e => state.installPostBootCleanup = e.target.checked
            }),
            'Install post-boot cleanup task'
        ),
        el('p', { class: 'hint' },
            'Re-removes apps and re-applies tweaks if Windows Update brings them back. ' +
            'Windows can also add removed scheduled tasks again after the installation, and only this cleanup removes those. ' +
            'Adds a scheduled task that runs 10 minutes after boot, 1 minute after every sign-in, ' +
            'daily at 03:00, and when Windows Update has installed an update. Tailored to your catalog selections; idempotent.'
        ),

        el('label', { class: 'checkbox-label' },
            el('input', {
                id: 'log-build-output', type: 'checkbox',
                checked: state.logBuildOutput,
                onchange: e => { state.logBuildOutput = e.target.checked; renderStep(); }
            }),
            'Log build output'
        ),
        el('label', { class: 'checkbox-label', style: 'margin-left: 1.75em;' },
            el('input', {
                id: 'append-log', type: 'checkbox',
                checked: state.appendLog,
                disabled: !state.logBuildOutput,
                onchange: e => state.appendLog = e.target.checked
            }),
            'Append to existing log'
        ),
        el('p', { class: 'hint', style: 'margin-left: calc(24px + 1.75em);' },
            'Preserves entries from earlier builds; new output is appended to the end of the log file. ' +
            'Unchecked overwrites the log at the start of each build.'
        ),
        // Core mode toggle relocated to bottom of right column. Drawer (warning +
        // .NET 3.5 + hint) expands within this card so left column never reflows.
        el('label', { class: 'checkbox-label' },
            el('input', {
                id: 'core-mode', type: 'checkbox',
                checked: state.coreMode,
                onchange: e => {
                    state.coreMode = e.target.checked;
                    autofillOutputPath();
                    renderStep();
                }
            }),
            'Build tiny11 Core (smaller, non-serviceable)'
        ),
        coreDrawer
    );

    return el('section', { class: 'form step1-grid' }, leftCard, rightCard);
}

onPs(msg => {
    const p = msg.payload || {};
    if (msg.type === 'iso-validated') {
        // v1.0.8 audit WARNING ui B4: drop stale validate-iso reply. User
        // retyped the path before this reply arrived; this is for an old
        // request. Filtering on p.path !== state.source uses the C#-side
        // path echo (IsoHandlers.cs:61) without needing a request-ID round-
        // trip. Residual edge case: typing A -> B -> A would re-accept A's
        // first reply, but the spinner-elapsed counter gives the user a
        // visual hint that something is off.
        if (p.path && p.path !== state.source) return;
        stopValidationSpinner();
        state.editions = p.editions;
        state.edition = (p.editions && p.editions[0] && p.editions[0].index) || null;
        state.source = p.path || state.source;
        // v1.0.9 smoke 5: clear sourceError on successful validation. Previously
        // the error lived on the DOM banner and was cleared by re-render; now it
        // lives in state and must be explicitly cleared.
        state.sourceError = '';
        renderStep();
    } else if (msg.type === 'iso-error') {
        if (p.path && p.path !== state.source) return;  // stale response
        stopValidationSpinner();
        // v1.0.9 smoke 5: stash error in state so it survives re-renders triggered
        // by unrelated field validations. renderSourceStep reads state.sourceError
        // when constructing the errorBanner.
        state.sourceError = p.message || '';
        renderStep();
    } else if (msg.type === 'validated-scratch') {
        if (p.path && p.path !== state.scratchDir) return;  // stale response
        state.validatingScratch = false;
        state.scratchError = p.valid ? '' : (p.message || 'Validation failed.');
        renderStep();
    } else if (msg.type === 'validated-output') {
        if (p.path && p.path !== state.outputPath) return;  // stale response
        state.validatingOutput = false;
        state.outputError = p.valid ? '' : (p.message || 'Validation failed.');
        state.outputExists = p.exists === true;
        renderStep();
    } else if (msg.type === 'browse-result') {
        if (!p.path) return; // user canceled the dialog
        if (p.context === 'source') setSource(p.path);
        else if (p.context === 'scratch') {
            state.scratchDir = p.path;
            state.scratchError = '';
            autofillOutputPath();
            dispatchScratchValidation(p.path);
            renderStep();
        }
        else if (p.context === 'output')  {
            state.outputPath = p.path;
            state.outputPathIsAuto = false;
            state.outputError = '';
            dispatchOutputValidation(p.path);
            renderStep();
        }
        else if (p.context === 'profile-save') {
            ps({ type: 'save-profile', payload: { path: p.path, selections: pendingSaveProfileSelections } });
            pendingSaveProfileSelections = null;
            state.profileStatus = { kind: 'progress', message: 'Saving profile…' };
            renderStep();
        }
        else if (p.context === 'profile-load') {
            ps({ type: 'load-profile', payload: { path: p.path } });
            state.profileStatus = { kind: 'progress', message: 'Loading profile…' };
            renderStep();
        }
    } else if (msg.type === 'profile-loaded') {
        resetSelections();
        for (const [k, v] of Object.entries(p.selections || {})) state.selections[k] = v;
        // v1.0.8 audit WARNING ui B5: reset drill + search so the loaded
        // profile shows the category overview, not a stale drilled-in/search
        // view from before the load.
        state.search = '';
        state.drilledCategory = null;
        state.profileStatus = { kind: 'success', message: `Profile loaded: ${p.path}` };
        renderStep();
    }
});

// The result of a build names the work folders that are still there, if any, and the part of an ISO.
function noteLeftover(result) {
    state.partialIso = result.partialIso || '';
    state.leftover = !!result.leftover;
    if (!result.leftover) return;
    state.mountDir = result.leftover.mountDir;
    state.sourceDir = result.leftover.sourceDir;
}

// Extended onPs handler — Task 22 build-progress/complete/error + profile-saved + handler-error.
onPs(msg => {
    const p = msg.payload || {};
    if (msg.type === 'build-progress' && (p.phase === 'warning' || p.phase === 'cleanup-warn')) {
        // Kept for the result card: the next marker would replace it within moments. cleanup-warn is the Standard
        // pipeline's word that it could not delete its work folders.
        state.buildWarnings.push(p.step || '');
    } else if (msg.type === 'build-progress') {
        // mount-state markers carry mountActive / mountDir / sourceDir. They
        // also flow through state.progress so any UI element that watches
        // progress still works, but the dedicated fields are what
        // renderCleanupBlock reads to decide whether to show the button.
        if (p.phase === 'mount-state') {
            state.mountActive = (p.mountActive === true);
            if (p.mountActive === true) {
                if (p.mountDir)  state.mountDir  = p.mountDir;
                if (p.sourceDir) state.sourceDir = p.sourceDir;
            }
        }
        state.progress = p;
        renderStep();
    } else if (msg.type === 'build-complete') {
        state.building = false;
        state.canceling = false;
        noteLeftover(p);
        state.completed = p;
        state.lastBuiltIso = p.outputPath || '';
        renderStep();
    } else if (msg.type === 'build-error') {
        state.building = false;
        state.canceling = false;
        noteLeftover(p);
        if (state.pendingCleanupAfterCancel && !state.leftover && !state.mountActive) {
            // Canceled before anything was copied.
            state.pendingCleanupAfterCancel = false;
            state.cleaning = false;
            state.cleanupStatus = null;
        }
        if (state.pendingCleanupAfterCancel) {
            state.pendingCleanupAfterCancel = false;
            state.cleanupStatus = { kind: 'progress', message: 'Starting cleanup…' };
            state.step = 'build';
            state.completed = null;
            renderStep();
            ps({ type: 'start-cleanup', payload: { mountDir: state.mountDir, sourceDir: state.sourceDir, outputIso: state.lastBuiltIso } });
            return;
        }
        // v1.0.9: stash the error info on state and re-render Step 3 so Cards 1-3
        // stay visible and Card 4 transforms into the error view in place.
        state.buildError = {
            message: p.message || '',
            wasCanceled: ((p.message || '') + '').toLowerCase().includes('canceled by user'),
            logPath: p.logPath || null,
        };
        state.step = 'build';
        renderStep();
    } else if (msg.type === 'cleanup-progress') {
        state.cleaning = true;  // also when the launcher started it, to close the window during a build
        state.cleanupStatus = { kind: 'progress', message: `(${p.percent || 0}%) ${p.step || ''}` };
        renderStep();
    } else if (msg.type === 'cleanup-complete') {
        state.cleaning = false;
        state.cleanupStatus = { kind: 'success', message: p.message || 'Cleanup complete.' };
        state.mountActive = false;
        state.leftover = false;
        renderStep();
    } else if (msg.type === 'cleanup-error') {
        state.cleaning = false;
        state.cleanupStatus = { kind: 'error', message: p.message || 'Unknown cleanup error.' };
        renderStep();
    } else if (msg.type === 'cleanup-started') {
        // Acknowledgement that the handler accepted the request and spawned
        // pwsh. No UI change needed — cleanup-progress markers carry the
        // narrative from here.
    } else if (msg.type === 'profile-saved') {
        state.profileStatus = { kind: 'success', message: `Profile saved: ${p.path}` };
        renderStep();
    } else if (msg.type === 'handler-error') {
        console.error('Handler error:', p.message);
        // requestType names the request that failed. Only that request's state changes: a profile that is rejected while
        // a build runs says nothing about the build.
        const request = p.requestType;
        const message = p.message || 'unknown error';
        if (state.cleaning && request === 'start-cleanup') {
            // Without this the user is stuck on a "Starting cleanup…" spinner. The Retry cleanup button on the error
            // row gives them a way out.
            state.cleaning = false;
            state.pendingCleanupAfterCancel = false;
            state.cleanupStatus = { kind: 'error', message: 'Cleanup handler failed: ' + message };
            renderStep();
        } else if (state.building && request === 'start-build') {
            // The launcher refused before it started a build process, and the Build ISO click had already set
            // state.building, so the progress screen would stay forever. The client-side gates make this rare, so an
            // alert will do.
            state.building = false;
            Object.assign(state, state.beforeBuild);
            renderStep();
            window.alert('Build could not start: ' + message);
        } else if (state.building && request === 'cancel-build') {
            // The build still runs, so nothing may be cleaned up under it.
            state.canceling = false;
            state.cancelError = message;
            state.pendingCleanupAfterCancel = false;
            state.cleaning = false;
            state.cleanupStatus = null;
            renderStep();
        } else if (state.validating && request === 'validate-iso') {
            stopValidationSpinner();
            state.sourceError = message;
            renderStep();
        } else if (request === 'validate-output') {
            // No answer will come, and waiting for it would keep Next and Build ISO disabled.
            state.validatingOutput = false;
            renderStep();
        } else if (request === 'save-profile' || request === 'load-profile') {
            const verb = request === 'save-profile' ? 'saved' : 'loaded';
            state.profileStatus = { kind: 'error', message: `Profile not ${verb}: ${message}` };
            renderStep();
        } else if (request === 'open-folder') {
            state.openFolderError = message;
            renderStep();
        }
    }
});

// Velopack update indicator — Task 25.
// update-available -> stash {version, changelog}, un-hide pulsing dot.
// Click -> showUpdateConfirmModal() (v1.0.8 B9: replaces confirm()) -> ps({type:'apply-update'}).
// The badge is disabled from the Install click until the app restarts or update-error arrives, and while a build or
// cleanup runs: installing ends the app. The launcher refuses an update then as well.
//
// v1.0.13: re-check on window focus (was launch-only). The browser fires
// `focus` on the window only when the WHOLE WINDOW gains focus (alt-tab back
// from another app, restore from minimized, click the taskbar icon) — clicking
// within the already-focused WebView does NOT refire it, so there's no
// thrashing from in-app interaction. Cost vs. a 30-min setInterval: zero idle
// CPU wakeups, no timer handle, no background HTTPS calls. The throttle below
// caps actual checks at one per 5 minutes even if the user alt-tab-thrashes.
const UPDATE_CHECK_MIN_INTERVAL_MS = 5 * 60 * 1000;
let lastUpdateCheckMs = 0;
let pendingUpdate = null;

function canInstallUpdate() {
    return !state.building && !state.cleaning && !state.updateApplying;
}

function renderUpdateBadge() {
    const badge = document.getElementById('update-badge');
    const status = document.getElementById('update-status');
    if (!badge || !status || !pendingUpdate) return;
    const text = state.updateApplying ? `Downloading update v${pendingUpdate.version}...`
        : canInstallUpdate() ? `Update available: v${pendingUpdate.version} — click to install`
        : `Update available: v${pendingUpdate.version} — it can be installed when the build or cleanup has finished`;
    badge.classList.remove('hidden');
    badge.disabled = !canInstallUpdate();
    badge.title = text;
    badge.dataset.tooltip = text;
    badge.setAttribute('aria-label', text);

    status.textContent = state.updateApplying ? `Downloading update v${pendingUpdate.version}. The app restarts when it is done.`
        : state.updateError ? `Update not installed: ${state.updateError}`
        : '';
    status.hidden = !status.textContent;
    status.classList.toggle('error', !!state.updateError);
}

onPs(msg => {
    const p = msg.payload || {};
    if (msg.type === 'update-available') {
        pendingUpdate = { version: p.version || '', changelog: p.changelog || '' };
        renderUpdateBadge();
    } else if (msg.type === 'update-applying') {
        state.updateApplying = true;
        renderStep();
    } else if (msg.type === 'update-error') {
        console.error('Update error:', p.message);
        if (p.requestType !== 'apply-update') return;  // a failed check, for example without a network
        state.updateApplying = false;
        state.updateError = p.message || 'unknown error';
        renderStep();
    }
});

document.addEventListener('DOMContentLoaded', () => {
    // v1.0.8 audit WARNING ui B6: single consolidated boot handler. Pre-fix
    // there were TWO DOMContentLoaded handlers (one near line 1102 doing
    // initTheme/renderStep/__appVersion, one here wiring the update badge +
    // request-update-check). Both fired on the same event; boot order
    // depended on registration order. Now: explicit ordered sequence.
    initTheme();
    // v1.0.9: scratchDir is now boot-populated from __autoScratchPath; prefill
    // outputPath via the existing helper so the required-field gate is satisfied
    // out of the box.
    autofillOutputPath();
    resetSelections();

    // Wire update-badge click. Defensive: if the badge element is missing
    // (HTML refactor), skip badge wiring but still continue with renderStep
    // and request-update-check below.
    const badge = document.getElementById('update-badge');
    if (badge) {
        badge.addEventListener('click', () => {
            if (!pendingUpdate) return;
            // v1.0.8 audit WARNING ui B9: in-app modal replaces window.confirm
            // (which paused the WebView2 message pump for the modal's lifetime).
            showUpdateConfirmModal(pendingUpdate, () => {
                if (!canInstallUpdate()) return;
                state.updateApplying = true;
                state.updateError = '';
                renderStep();
                ps({ type: 'apply-update', payload: {} });
            });
        });
    }

    renderStep();

    const ver = document.getElementById('app-version');
    if (ver && typeof window.__appVersion === 'string') ver.textContent = window.__appVersion;

    // JS-initiated update-check handshake. C# UpdateHandlers receives this and
    // fires UpdateNotifier.CheckAsync; the response comes back as update-available
    // (or update-error) through the bridge. This guarantees the JS-side listener
    // is wired before C# sends, eliminating the post-Navigation race that hid
    // the badge in the prior smoke session.
    // v1.0.13: stamp lastUpdateCheckMs BEFORE dispatching so the focus-event
    // listener below (registered immediately after this) doesn't immediately
    // refire a redundant second check if the user happens to alt-tab right
    // after boot. The 5-min throttle uses this timestamp as its baseline.
    lastUpdateCheckMs = Date.now();
    ps({ type: 'request-update-check', payload: {} });

    // v1.0.13: re-check on window focus (was launch-only). See
    // UPDATE_CHECK_MIN_INTERVAL_MS comment block above for the rationale +
    // throttle design + why this is strictly lighter than a setInterval timer.
    window.addEventListener('focus', () => {
        // Skip while a previously-detected update is mid-download/apply, or
        // cannot be installed yet (badge.disabled). UpdateNotifier +
        // UpdateManager share a single Velopack instance; racing CheckAsync
        // against an in-flight ApplyAndRestartAsync could cause spurious
        // HTTP traffic or transient errors during the brief window before
        // ApplyUpdatesAndRestart tears the process down.
        const focusBadge = document.getElementById('update-badge');
        if (focusBadge && focusBadge.disabled) return;
        // Throttle: never fire more than once per UPDATE_CHECK_MIN_INTERVAL_MS,
        // even if the user alt-tab-thrashes. lastUpdateCheckMs is stamped at
        // boot (above) and updated below before each dispatch.
        if (Date.now() - lastUpdateCheckMs < UPDATE_CHECK_MIN_INTERVAL_MS) return;
        lastUpdateCheckMs = Date.now();
        ps({ type: 'request-update-check', payload: {} });
    });
});
