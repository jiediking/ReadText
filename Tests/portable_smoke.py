"""Silent checks on a dedicated disposable runtime only. Never uses production ports or keys."""
from pathlib import Path
import http.client, json, os, socket, ssl, subprocess, sys, tempfile, time

root = Path(sys.argv[1]).resolve()
if ".build" not in root.parts or not (root / ".read-text-test").is_file():
    raise SystemExit("Expected a dedicated test directory under .build")
resources = Path(sys.argv[2]).resolve() if len(sys.argv)>2 else Path("Resources/LocalSpeech").resolve()
launcher = resources / "read-text-local.sh"
with tempfile.TemporaryDirectory(dir=root) as home:
    for name in ("mlx", "voicebox"):
        env = dict(HOME=home, PATH="/usr/bin:/bin:/usr/sbin:/sbin", TMPDIR=home, LANG="en_US.UTF-8",
                   READTEXT_LOCAL_ROOT=str(root), READTEXT_CONTROL_OWNER="isolated-smoke")
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        runtime = root / name / "v2"
        py = runtime / "venv/bin/python"
        assert py.resolve().is_relative_to(root/"tools")
        subprocess.run([str(py), "-ISB", str(Path(__file__).with_name("python_security.py"))],
                       env=env, check=True, timeout=30)
        subprocess.run([str(py), "-IB", str(resources/"runtime-check.py"), name, "--status"],
                       env=env, cwd=runtime, check=True, timeout=30)
        if name == "mlx":
            subprocess.run([str(py), "-I", "-B", str(Path(__file__).with_name("mlx_startup.py"))],
                           env=env, check=True, timeout=180)
        if name == "voicebox":
            subprocess.run([str(py), "-I", "-B", str(Path(__file__).with_name("runtime_guards.py")),
                            "--japanese", str(resources)], env=env, check=True, timeout=60)
            subprocess.run([str(py), "-I", "-B", str(Path(__file__).with_name("runtime_guards.py")),
                            "--installed-dictionary", str(resources)], env=env, check=True, timeout=60)
            subprocess.run([str(py), "-I", "-B", str(Path(__file__).with_name("voicebox_imports.py")), str(resources)],
                           env=env, check=True, timeout=180)
        token = (runtime/"provisioned").stat().st_ino
        args = ["/bin/zsh","-f",str(launcher)]
        subprocess.run(args+["prepare",name,str(port)],env=env,check=True,timeout=15)
        assert token == (runtime/"provisioned").stat().st_ino
        p = subprocess.Popen(args+["start",name,str(port)],env=env,stdin=subprocess.PIPE)
        try:
            for _ in range(750):
                assert p.poll() is None, f"{name} exited {p.returncode}"
                if (runtime/"installed-version").is_file():
                    try:
                        with socket.create_connection(("127.0.0.1",port),timeout=1): break
                    except OSError: pass
                time.sleep(.2)
            else: raise RuntimeError(f"{name} timed out")
            path = "/" if name=="mlx" else "/models/status"
            folder = runtime/"identity"
            pair = json.loads((folder/"pair.json").read_text())
            for authorized in [False, True]:
                c = http.client.HTTPSConnection("127.0.0.1",port,timeout=25,
                        context=ssl.create_default_context(cafile=str(folder/"server.pem")))
                headers={"X-Read-Text-Client":"isolated-smoke"}
                if authorized: headers["Authorization"]="Bearer "+pair["speech" if name=="mlx" else "manage"]
                c.request("GET",path,headers=headers)
                result=c.getresponse()
                assert result.status==(200 if authorized else 403),result.status
                data=result.read()
                c.close()
            assert (b"MLX Audio" in data if name=="mlx" else isinstance(json.loads(data)["models"],list))
            p.stdin.write(b"q")
            p.stdin.flush()
            assert p.wait(timeout=25)==0
            print("PASS",name,"reuse, start, authenticated discovery, refuse anonymous, clean shutdown",flush=True)
        finally:
            if p.poll() is None:
                p.terminate()
                try: p.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
