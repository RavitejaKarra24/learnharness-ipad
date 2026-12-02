// Injected at document start into the LearnHarness page.
//
// LearnHarness's desktop shell exposes `window.lh` (electron/preload.cjs). Its
// attachment features insert *file paths on the machine running the server*. On
// iPad, picked or dropped files are first sent to the Mac (into the uploads
// folder) and then handed to the page's own code with their Mac paths, so the
// unmodified app inserts them exactly as it does on the desktop.
(() => {
	"use strict";
	const native = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lhNative;
	if (!native || window.lh) return;

	const call = (op, args) => native.postMessage(Object.assign({ op }, args || {}));
	const CHUNK = 768 * 1024;
	const resolvedPaths = new Map();
	const replayed = new WeakSet();
	const fileKey = (file) => [file.name, file.size, file.lastModified, file.type].join("\u0000");

	const batchId = () => {
		const d = new Date();
		const p = (n) => String(n).padStart(2, "0");
		return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}-${Math.random().toString(36).slice(2, 6)}`;
	};

	const toBase64 = (buffer) => {
		const bytes = new Uint8Array(buffer);
		let binary = "";
		for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
		return btoa(binary);
	};

	// ── Progress / error toast ────────────────────────────────────────────────
	let toast = null;
	let toastTimer = 0;
	const showToast = (text, isError) => {
		clearTimeout(toastTimer);
		if (!toast) {
			toast = document.createElement("div");
			toast.setAttribute("role", "status");
			toast.style.cssText = "position:fixed;left:50%;bottom:24px;transform:translateX(-50%);z-index:2147483647;max-width:min(90vw,420px);padding:9px 14px;border-radius:10px;font:500 13px/1.35 -apple-system,system-ui,sans-serif;box-shadow:0 6px 24px rgba(0,0,0,.25);pointer-events:none;transition:opacity .2s";
		}
		toast.style.background = isError ? "rgba(160,30,30,.94)" : "rgba(28,28,30,.92)";
		toast.style.color = "#fff";
		toast.style.opacity = "1";
		toast.textContent = text;
		if (!toast.isConnected) document.body.appendChild(toast);
		if (isError) toastTimer = setTimeout(hideToast, 5000);
	};
	const hideToast = () => {
		if (!toast) return;
		toast.style.opacity = "0";
		toastTimer = setTimeout(() => toast && toast.remove(), 250);
	};
	const showError = (error) => showToast(`Couldn’t send to your Mac: ${(error && error.message) || error}`, true);

	// ── Uploads ──────────────────────────────────────────────────────────────
	async function sendFiles(files) {
		const pending = files.filter((file) => !resolvedPaths.has(fileKey(file)));
		if (pending.length === 0) return;
		const total = pending.reduce((sum, file) => sum + file.size, 0) || 1;
		const batch = batchId();
		let sent = 0;
		showToast(pending.length === 1 ? `Sending “${pending[0].name}” to your Mac…` : `Sending ${pending.length} files to your Mac…`);
		for (const file of pending) {
			const id = await call("upload.begin", { batch, path: file.name || "attachment", size: file.size });
			try {
				for (let offset = 0; offset < file.size; offset += CHUNK) {
					const buffer = await file.slice(offset, offset + CHUNK).arrayBuffer();
					await call("upload.chunk", { id, data: toBase64(buffer) });
					sent += buffer.byteLength;
					showToast(`Sending to your Mac… ${Math.min(100, Math.round((sent * 100) / total))}%`);
				}
				resolvedPaths.set(fileKey(file), await call("upload.finish", { id }));
			} catch (error) {
				call("upload.abort", { id }).catch(() => {});
				throw error;
			}
		}
	}

	// Paperclip → Files: hold the change event, upload, then replay it to the app.
	document.addEventListener("change", (event) => {
		const input = event.target;
		if (replayed.has(event) || !(input instanceof HTMLInputElement) || input.type !== "file") return;
		if (input.getAttribute("data-testid") !== "attach-files-input") return;
		const files = Array.from(input.files || []);
		if (files.length === 0) return;
		event.stopImmediatePropagation();
		sendFiles(files).then(() => {
			hideToast();
			const replay = new Event("change", { bubbles: true });
			replayed.add(replay);
			input.dispatchEvent(replay);
		}, (error) => {
			showError(error);
			input.value = "";
		});
	}, true);

	// Drag and drop (from Files or another app in Split View) into the lesson area.
	window.addEventListener("drop", (event) => {
		if (replayed.has(event)) return;
		const target = event.target;
		const zone = target instanceof Element ? target.closest('[data-testid="file-path-drop-zone"]') : null;
		const transfer = event.dataTransfer;
		if (!zone || !transfer || !Array.from(transfer.types || []).includes("Files")) return;
		const files = Array.from(transfer.files || []);
		if (files.length === 0) return;
		event.preventDefault();
		event.stopImmediatePropagation();
		sendFiles(files).then(() => {
			hideToast();
			const copy = new DataTransfer();
			for (const file of files) copy.items.add(file);
			const replay = new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: copy });
			replayed.add(replay);
			(target.isConnected ? target : zone).dispatchEvent(replay);
		}, (error) => {
			showError(error);
			zone.dispatchEvent(new DragEvent("dragend", { bubbles: true }));
		});
	}, true);

	// ── The desktop bridge surface the app looks for ─────────────────────────
	Object.defineProperty(window, "lh", {
		configurable: false,
		enumerable: false,
		writable: false,
		value: Object.freeze({
			platform: "ipad",
			getPathForFile(file) {
				const path = resolvedPaths.get(fileKey(file));
				if (!path) throw new Error("This file has not been sent to the Mac.");
				return path;
			},
			chooseAttachmentFolder: () => call("folder.choose"),
			expandWindow() {},
			setAppearance(appearance) {
				if (appearance && typeof appearance.background === "string") call("appearance", { mode: String(appearance.mode || ""), background: appearance.background }).catch(() => {});
			},
		}),
	});
})();
