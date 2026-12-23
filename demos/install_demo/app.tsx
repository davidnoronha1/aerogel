// Both pages of the demo. Built with `bun build` into js_dist/app.js and served next to
// hello/ and installer/, whichever of the two is the app directory.
import { render, type ComponentChildren, type ComponentType } from "preact";
import { useEffect, useState } from "preact/hooks";

const installer = () => (window as any)["🦆"]?.installer;

/** `run(action, labels)` runs an action while `busy`, and keeps `status` up to date. */
function useStatus(initial: string) {
	const [status, setStatus] = useState({ kind: "", text: initial });
	const [busy, setBusy] = useState(false);
	const run = async (action: () => Promise<unknown>, { doing, done, failed }: { doing: string; done: string; failed: string }) => {
		setBusy(true);
		setStatus({ kind: "", text: doing });
		try {
			await action();
			setStatus({ kind: "ok", text: done });
		} catch (err: any) {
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

interface PageProps {
	titlebar: ComponentChildren;
	title: ComponentChildren;
	text: string;
	status: { kind: string; text: string };
	children?: ComponentChildren;
}

function Page({ titlebar, title, text, status, children }: PageProps) {
	return (
		<>
			<div class="titlebar">{titlebar}</div>
			<div class="container">
				<div class="card">
					<h1>{title}</h1>
					<p>{text}</p>
					<div class="actions">{children}</div>
					<div id="status" class={status.kind}>{status.text}</div>
				</div>
			</div>
		</>
	);
}

/** "Overlay Active" while the page draws into the window's title bar. */
function OverlayBadge() {
	const overlay = (navigator as any).windowControlsOverlay;
	const [visible, setVisible] = useState(Boolean(overlay?.visible));
	useEffect(() => {
		if (!overlay) return undefined;
		const update = () => setVisible(overlay.visible);
		overlay.addEventListener("geometrychange", update);
		return () => overlay.removeEventListener("geometrychange", update);
	}, []);
	return <span>{visible ? "Overlay Active" : "Installed"}</span>;
}

export function Hello() {
	const { status, busy, run } = useStatus("");
	return (
		<Page
			titlebar={<><span>Aerogel</span><OverlayBadge /></>}
			title={<><span class="status-indicator" />Application Running</>}
			text="Aerogel microapp is running in standalone window mode."
			status={status}
		>
			<button disabled={busy} onClick={() => run(uninstall, UNINSTALL)}>Uninstall Application</button>
		</Page>
	);
}

export function Installer() {
	const { status, busy, run } = useStatus("Ready");
	const [prompt, setPrompt] = useState<any>(null);

	useEffect(() => {
		const keepPrompt = (e: Event) => {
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

	return (
		<Page
			titlebar="Aerogel Installer"
			title="Install Application"
			text="Register desktop shortcuts and configure standalone window launch."
			status={status}
		>
			<button class="btn-primary" disabled={busy} onClick={() => run(install, INSTALL)}>Install Application</button>
			<button disabled={busy} onClick={() => run(uninstall, UNINSTALL)}>Uninstall Application</button>
		</Page>
	);
}

export const show = (Component: ComponentType) => render(<Component />, document.body);
