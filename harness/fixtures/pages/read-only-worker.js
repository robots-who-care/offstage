// The worker read-only.html tries to start: it answers each message, so a started worker is plain to see.
onmessage = (event) => postMessage('worker heard ' + String(event.data));
