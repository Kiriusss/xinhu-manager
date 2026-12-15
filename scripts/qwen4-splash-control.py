"""Start and stop only the per-user, on-demand Splash process owned by Qwen 服务."""
import argparse, fcntl, json, os, plistlib, socket, subprocess, sys, time, urllib.request
from pathlib import Path
os.umask(0o077)
home=Path.home()
state=home/'.local/state/qwen4-splash'
storage=home/'.local/share/qwen4-splash'
engine=home/'.local/opt/splash-1.8.1-arm64-macos26'
profiles={'oq4e':('exa-quants','Qwen4-35B-A3B-Uncensored-oQ4e-mtp',7),
          'qat':('local','Qwen4-35B-A3B-QAT-5.2bit-Uncensored-MLX',10)}
selection=storage/'config/active-profile'
draft='Qwen4-35B-A3B-DFlash2'
model_id='qwen4-35b-a3b'
parser=argparse.ArgumentParser()
parser.add_argument('action',choices=('start','stop','status','check','select-qat','select-oq4e'))
parser.add_argument('context',nargs='?',choices=('128K','256K','384K','512K'),default='128K')
parser.add_argument('effort',nargs='?',choices=('off','low','high','xhigh'),default='off')
parser.add_argument('--staging',action='store_true',help='Use the separate 8001 validation service')
parser.add_argument('--profile',choices=tuple(profiles),help='Profile for a staging run or offline check')
args=parser.parse_args()
if args.profile and args.action!='check' and not (args.action=='start' and args.staging):
 parser.error('--profile 仅用于预检或独立验证服务')
profile=args.profile or (selection.read_text().strip() if selection.exists() and args.action in ('start','check') else 'oq4e')
if profile not in profiles:sys.exit('未知模型配置 '+profile)
owner,target,shards=profiles[profile]
port=8001 if args.staging else 8000
if args.staging:state/='staging'
state.mkdir(exist_ok=True,parents=True)
log=state/'server.log'
label='local.kirius.qwen4-splash'+('-stage' if args.staging else '')
domain='gui/'+str(os.getuid())
service=domain+'/'+label
plist=state/(label+'.plist')
url=f'http://127.0.0.1:{port}'
opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
def fetch(path):
 try:
  with opener.open(url+path,timeout=2) as r:return json.load(r)
 except (OSError,ValueError,TimeoutError):return {}
def running():
 return any(x.get('id')==model_id and x.get('owned_by')=='splash' for x in fetch('/v1/models').get('data',[]))
def occupied(port):
 with socket.socket() as sock:
  sock.settimeout(.5)
  return sock.connect_ex(('127.0.0.1',port))==0
def launch(*items):
 return subprocess.run(['/bin/launchctl',*items],text=True,capture_output=True)
def registered():
 return launch('print',service).returncode==0
def stop():
 if not registered():
  if occupied(port):sys.exit(f'{port} 端口由本服务以外的进程占用，未停止它。')
  print('服务已停止。');return
 result=launch('bootout',service)
 if result.returncode and registered():sys.exit('停止失败 '+result.stderr[:200])
 for _ in range(180):
  if not registered() and not occupied(port):
   print('已停止 Qwen4 本地服务。');return
  time.sleep(.25)
 sys.exit('原服务正在退出，请检查服务日志。')
def command():
 return ['serve','--model',owner+'/'+target,
   '--model-dir',str(storage/'models'/target),'--draft-model',str(storage/'models'/draft),
   '--offline','--host','127.0.0.1','--port',str(port),'--served-model-name',model_id,
   '--announce-served-name','--max-context',args.context,'--max-concurrent-requests','1',
   '--kv-format','int8','--default-reasoning-effort',args.effort,
   *(['--max-memory','23G'] if profile=='qat' else []),
   '--max-cache-disk','8G','--idle-release','10m','--allow-idle-sleep']
def update_clients():
 if args.staging:return
 tool=home/'scripts/qwen4-client-context.py'
 if not tool.exists():return
 try:
  result=subprocess.run(['/usr/bin/python3','-I','-B',str(tool),args.context],capture_output=True,timeout=15)
  if result.returncode==0:return
 except (subprocess.TimeoutExpired,OSError):
  pass
 with log.open('a') as f:print('模型已启动，但客户端配置同步失败。请检查 qwen4-client-context.py --check。',file=f)
 sys.exit('模型已启动，客户端窗口同步失败，请查看日志。')
def verify(which):
 _,folder,count=profiles[which]
 path=storage/'models'/folder
 index=path/'model.safetensors.index.json'
 tokenizer=path/('tokenizer.json' if which=='qat' else 'tokenizer-compat/tokenizer.json')
 for f in [index,path/'config.json',storage/'models'/draft/'model.safetensors',tokenizer]:
  if not f.is_file():sys.exit('缺少文件 '+str(f))
 files=set(json.loads(index.read_bytes())['weight_map'].values())
 if len(files)!=count:sys.exit('权重分片数量不符 '+folder)
 sizes={}
 if which=='qat':
  sizes=json.loads((storage/'config'/(folder+'.json')).read_bytes())['shard_bytes']
  if set(sizes)!=files:sys.exit('权重分片清单不符 '+folder)
 for name in files:
  f=path/name
  if Path(name).name!=name or not name.endswith('.safetensors') or not f.is_file() or f.stat().st_size<8 or (sizes and f.stat().st_size!=sizes[name]):
   sys.exit('缺少或损坏的模型分片 '+name)
def select_profile(which):
 if args.staging or registered() or occupied(port):sys.exit('请先停止正式服务，再切换模型。')
 verify(which)
 tmp=selection.with_suffix('.'+str(os.getpid())+'.tmp')
 with tmp.open('x') as f:
  f.write(which+'\n')
  f.flush()
  os.fsync(f.fileno())
 tmp.replace(selection)
 print('下次启动将使用 '+profiles[which][1])
def start():
 if registered() and running():
  print(f'Qwen4 正在运行，地址为 {url}/v1。更改参数需先停止。');return
 if occupied(port):sys.exit(f'{port} 端口已占用，未更改其他服务。')
 if registered():stop()
 verify(profile)
 if log.exists() and log.stat().st_size>8*2**20:log.replace(log.with_suffix('.log.prev'))
 with log.open('a') as handle:
  print(time.strftime('%Y-%m-%d %H:%M:%S'),'Qwen4 · Inco DFlash2',target,args.context,args.effort,file=handle)
 job={'Label':label,'RunAtLoad':True,'KeepAlive':False,'ProcessType':'Interactive','ExitTimeOut':35,
      'ProgramArguments':[str(engine/'python/bin/python3'),'-Is','-B','-u',str(engine/'install/launcher.py'),*command()],
      'WorkingDirectory':str(storage),'StandardOutPath':str(log),'StandardErrorPath':str(log),
      'EnvironmentVariables':{'HOME':str(home),'PATH':'/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin','LANG':'en_US.UTF-8','HF_HUB_OFFLINE':'1','SPLASH_DATA_DIR':str(storage/'runtime')}}
 tmp=plist.with_suffix('.tmp')
 tmp.write_bytes(plistlib.dumps(job));tmp.replace(plist)
 result=launch('bootstrap',domain,str(plist))
 if result.returncode:sys.exit('启动失败 '+result.stderr.strip())
 start_time=time.monotonic()
 while time.monotonic()-start_time<540:
  if running() and fetch('/ready').get('status')=='ready':
   update_clients()
   print(f'Qwen4 已就绪 · {url}/v1 · {model_id} · {args.context} · {args.effort}');return
  if time.monotonic()-start_time>4:
   p=launch('print',service)
   if p.returncode or ('last exit code =' in p.stdout and 'pid =' not in p.stdout):
    break
  time.sleep(1)
 if registered():launch('bootout',service)
 sys.exit('服务未能就绪，请查看 '+str(log))
if args.action=='status':
 print('running' if running() else 'stopped')
elif args.action=='check':
 verify(profile)
 sys.path.insert(0,str(engine))
 from install.launcher import parse_args
 opt=parse_args(command())
 print(opt.model,opt.served_model_name,opt.port,opt.max_context,opt.default_reasoning_effort)
else:
 with (state/'operation.lock').open('a') as lock:
  try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
  except BlockingIOError:sys.exit('启动或停止操作进行中，请稍候。')
  if args.action=='start':start()
  elif args.action.startswith('select-'):select_profile(args.action[7:])
  else:stop()
