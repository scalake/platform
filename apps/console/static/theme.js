// Runs before the first paint, so that a chosen theme does not flash.
try {
	const theme = localStorage.getItem('theme');
	if (theme === 'light' || theme === 'dark') document.documentElement.dataset.theme = theme;
} catch {
	// Storage can be blocked. The theme of the system applies.
}
