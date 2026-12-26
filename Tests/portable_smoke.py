"""Silent checks on a dedicated disposable runtime only. Never uses production ports or keys."""
from pathlib import Path
import json, socket, subprocess, sys, tempfile, time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from isolated_runtime import OWNER, check_installed, connect, offline_environment, pairing, service_command, test_root

root = test_root(sys.argv[1])
resources = Path(sys.argv[2]).resolve() if len(sys.argv)>2 else Path("Resources/LocalSpeech").resolve()
launcher = resources / "read-text-local.sh"
check_installed(root, ("mlx", "voicebox"), resources)
with tempfile.TemporaryDirectory(dir=root) as home:
    for name in ("mlx", "voicebox"):
        env = offline_environment(root, home)
        port, prefix = service_command(root)
        runtime = root / name / "v2"
        py = runtime / "venv/bin/python"
        subprocess.run([*prefix, str(py), "-ISB", str(Path(__file__).with_name("python_security.py"))],
                       env=env, check=True, timeout=30)
        subprocess.run([*prefix, str(py), "-IB", str(resources/"runtime-check.py"), name, "--status"],
                       env=env, cwd=runtime, check=True, timeout=30)
        if name == "mlx":
            subprocess.run([*prefix, str(py), "-I", "-B", str(Path(__file__).with_name("mlx_startup.py"))],
                           env=env, check=True, timeout=180)
        if name == "voicebox":
            subprocess.run([*prefix, str(py), "-I", "-B", str(Path(__file__).with_name("runtime_guards.py")),
                            "--japanese", str(resources)], env=env, check=True, timeout=60)
            subprocess.run([*prefix, str(py), "-I", "-B", str(Path(__file__).with_name("runtime_guards.py")),
                            "--installed-dictionary", str(resources)], env=env, check=True, timeout=60)
            subprocess.run([*prefix, str(py), "-I", "-B", str(Path(__file__).with_name("voicebox_imports.py")), str(resources)],
                           env=env, check=True, timeout=180)
        token = (runtime/"provisioned").stat().st_ino
        args = [*prefix,"/bin/zsh","-f",str(launcher)]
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
            pair = pairing(runtime)
            for authorized in [False, True]:
                c = connect(pair, port, 25)
                headers={"X-Read-Text-Client":OWNER}
                if authorized: headers["Authorization"]="Bearer "+pair["speech" if name=="mlx" else "manage"]
                try:
                    c.request("GET",path,headers=headers)
                    result=c.getresponse()
                    assert result.status==(200 if authorized else 403),result.status
                    data=result.read()
                finally:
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
            p.stdin.close()
