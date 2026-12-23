// Both pages of the demo, without a build step. Aerogel serves these shared files next to
// hello/ and installer/, whichever of the two is the app directory.
import { h, render } from "/vendor/preact.mjs";
import { useEffect, useState } from "/vendor/hooks.mjs";
import htm from "/vendor/htm.mjs";

const html = htm.bind(h);
const installer = () => window["🦆"]?.installer;

/** `run(action, labels)` runs an action while `busy`, and keeps `status` up to date. */
function useStatus(initial) {
	const [status, setStatus] = useState({ kind: "", text: initial });
	const [busy, setBusy] = useState(false);
	const run = async (action, { doing, done, failed }) => {
		setBusy(true);
		setStatus({ kind: "", text: doing });
		try {
			await action();
			setStatus({ kind: "ok", text: done });
		} catch (err) {
			console.error(failed, err);
			setStatus({ kind: "err", text: `${failed}: ${err.message}` });
		} finally {
			setBusy(false);
		}
	};
	return { status, busy, run };
}

const UNINSTALL = { doing: "Uninstalling...", done: "Uninstalled successfully", failed: "Uninstall failed" };
const INSTALL = { doing: "Installing...", done: "Installed successfully", failed: "Installation failed" };
const uninstall = () => installer()?.uninstall();

const Page = ({ titlebar, title, text, status, children }) => html`
	<div class="titlebar">${titlebar}</div>
	<div class="container">
		<div class="card">
			<h1>${title}</h1>
			<p>${text}</p>
			<div class="actions">${children}</div>
			<div id="status" class=${status.kind}>${status.text}</div>
		</div>
	</div>
`;

/** "Overlay Active" while the page draws into the window's title bar. */
function OverlayBadge() {
	const overlay = navigator.windowControlsOverlay;
	const [visible, setVisible] = useState(!!overlay?.visible);
	useEffect(() => {
		if (!overlay) return;
		const update = () => setVisible(overlay.visible);
		overlay.addEventListener("geometrychange", update);
		return () => overlay.removeEventListener("geometrychange", update);
	}, []);
	return html`<span>${visible ? "Overlay Active" : "Installed"}</span>`;
}

export function Hello() {
	const { status, busy, run } = useStatus("");
	return html`<${Page}
		titlebar=${html`<span>Aerogel</span><${OverlayBadge} />`}
		title=${html`<span class="status-indicator"></span>Application Running`}
		text="Aerogel microapp is running in standalone window mode."
		status=${status}
	>
		<button disabled=${busy} onClick=${() => run(uninstall, UNINSTALL)}>Uninstall Application</button>
	<//>`;
}

export function Installer() {
	const { status, busy, run } = useStatus("Ready");
	const [prompt, setPrompt] = useState(null);

	useEffect(() => {
		const keepPrompt = (e) => {
			e.preventDefault();
			setPrompt(e);
		};
		window.addEventListener("beforeinstallprompt", keepPrompt);
		return () => window.removeEventListener("beforeinstallprompt", keepPrompt);
	}, []);

	const install = async () => {
		await installer()?.install();
		if (prompt) {
			prompt.prompt();
			await prompt.userChoice;
			setPrompt(null);
		}
	};

	return html`<${Page}
		titlebar="Aerogel Installer"
		title="Install Application"
		text="Register desktop shortcuts and configure standalone window launch."
		status=${status}
	>
		<button class="btn-primary" disabled=${busy} onClick=${() => run(install, INSTALL)}>Install Application</button>
		<button disabled=${busy} onClick=${() => run(uninstall, UNINSTALL)}>Uninstall Application</button>
	<//>`;
}

export const show = (Component) => render(html`<${Component} />`, document.body);
