"""
apply_batfish_to_frr.py

从 Batfish 获取 OSPF 路由并生成 FRR 配置文件到 conf/fattree2-ospf/configs/，以便在 FRR 容器中加载。

用法：
python3 apply_batfish_to_frr.py --snapshot-dir ./conf/fattree2-ospf --snapshot-name ospf-snapshot --out-topology ./conf/fattree2-ospf/topology.json

注意：需要 pybatfish 环境和 Batfish 服务可达。
"""
import argparse
import time
from pybatfish.client.session import Session

from export_to_emulator import df_to_emulator_routes, generate_frr_configs

import pandas as pd
import os

parser = argparse.ArgumentParser()
parser.add_argument('--snapshot-dir', type=str, default='./conf/fattree2-ospf')
parser.add_argument('--snapshot-name', type=str, default='ospf-test-snapshot')
parser.add_argument('--out-topology', type=str, default='./conf/fattree2-ospf/topology.json')
parser.add_argument('--host', type=str, default='127.0.0.1')
parser.add_argument('--port', type=int, default=9996)
parser.add_argument('--push-url', type=str, help='如果需要，把生成的 FRR configs POST 到这个 URL（接收端在本地运行）')
parser.add_argument('--deploy-local-path', type=str, help='如果 FRR 也运行在当前服务器，指定本地 FRR 配置目录以直接写入并重启 FRR（例如 /etc/frr/configs）')
args = parser.parse_args()

print('Connecting to Batfish at', args.host, args.port)
s = Session(host=args.host, port=args.port)

s.set_network('ospf-test')
print('Initializing snapshot from', args.snapshot_dir)
s.init_snapshot(args.snapshot_dir, name=args.snapshot_name, overwrite=True)

# 读取 routes（通用 routes 查询），并筛选 OSPF
print('Querying routes from Batfish')
routes_df = s.q.routes().answer(args.snapshot_name).frame()

proto_cols = [c for c in routes_df.columns if 'Protocol' in c or 'SourceProtocol' in c]
if proto_cols:
    proto_col = proto_cols[0]
    ospf_df = routes_df[routes_df[proto_col].astype(str).str.contains('OSPF', na=False, case=False)]
else:
    print('Warning: 未检测到 Protocol 列，导出所有路由为 OSPF')
    ospf_df = routes_df

print('Converting DataFrame to route dicts')
routes = df_to_emulator_routes(ospf_df, area=1)

print('Generating FRR configs into configs/ ...')
# 将所有从 Batfish 导出的 area1 路由安装为 FRR 节点 1-3 的静态路由，使 FRR 将其 redistribute static 到 area0
written = generate_frr_configs(routes, topology_path=args.out_topology, frr_targets=[1,2,3])
print('Written:', written)
if args.push_url:
    # 读取每个生成的文件并 POST 到接收端
    import requests
    files_payload = []
    for p in written:
        try:
            with open(p, 'r', encoding='utf-8') as f:
                content = f.read()
            files_payload.append({'path': p.split('/')[-1], 'content': content})
        except Exception as e:
            print('读取文件失败', p, e)
    body = {'files': files_payload, 'restart': True}
    print('POSTing generated configs to', args.push_url)
    try:
        resp = requests.post(args.push_url, json=body, timeout=10)
        print('Push response:', resp.status_code, resp.text)
    except Exception as e:
        print('POST 失败:', e)

if args.deploy_local_path:
    # 把生成的配置复制到指定的本地 FRR 目录并尝试重启 frr 服务
    import shutil
    import subprocess
    deploy_dir = args.deploy_local_path
    print(f'Deploying generated configs to local FRR path: {deploy_dir}')
    try:
        for p in written:
            dest = os.path.join(deploy_dir, os.path.basename(p))
            print(f'Copy {p} -> {dest}')
            shutil.copy(p, dest)
        # 尝试重启 frr 服务
        print('Attempting to restart frr service (requires sudo)')
        subprocess.run(['sudo','systemctl','restart','frr'], check=False)
        print('frr restart attempted')
    except Exception as e:
        print('本地部署失败:', e)
