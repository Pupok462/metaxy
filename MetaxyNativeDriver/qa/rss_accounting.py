#!/usr/bin/env python3
"""Raw native RSS coverage: separate helper/host; no invented growth threshold."""
import math
def evaluate(rows):
    errors=[]
    if len(rows)<4:return {'status':'FAIL','errors':['Missing RSS snapshots']}
    if rows[0].get('sampleRole')!='initial' or not any(r.get('sampleRole')=='client-final' for r in rows) or rows[-1].get('sampleRole')!='drain-final':errors.append('Missing endpoint/drain roles')
    first=rows[0];previous=None
    for index,row in enumerate(rows):
        try:
            if row['sampleIndex']!=index:errors.append('RSS index gap')
            if any(row[k]!=first[k] for k in ('hostPID','driverHelperPID','sourceManifestSha256','binarySha256')):errors.append('RSS process/source identity changed')
            if not math.isfinite(row['monotonicSeconds']) or previous is not None and row['monotonicSeconds']<=previous:errors.append('RSS timestamps not strictly increasing')
            previous=row['monotonicSeconds']
            if any(type(row[k]['rssBytes']) is not int or row[k]['rssBytes']<=0 for k in ('coreaudiod','driverHelper')):errors.append('Missing/invalid separate RSS counters')
            if row['rssBytes']!=row['coreaudiod']['rssBytes']+row['driverHelper']['rssBytes']:errors.append('RSS aggregate not equal separate counters')
        except (KeyError,TypeError,ValueError):errors.append('Malformed RSS row')
    drains=[r for r in rows if r.get('sampleRole','').startswith('drain')]
    end=next((r for r in rows if r.get('sampleRole')=='client-final'),None)
    if end and (not drains or drains[-1]['monotonicSeconds']-end['monotonicSeconds']<120):errors.append('Full120s idle drain missing')
    if len(drains)<24:errors.append('Drain observations missing')
    if any(b['monotonicSeconds']-a['monotonicSeconds']>10 for a,b in zip(drains,drains[1:])):errors.append('Drain observation gap over10s')
    return {'status':'FAIL' if errors else 'PASS','errors':errors,'sampleCount':len(rows),'scope':'Separate exact per-driver helper RSS and coreaudiod RSS; combined only as corroboration, not exclusive plugin allocation attribution',
            'growthReview':'REQUIRED; no source-independent numeric RSS tolerance invented','hostStartBytes':first.get('coreaudiod',{}).get('rssBytes'),'hostEndBytes':rows[-1].get('coreaudiod',{}).get('rssBytes'),'helperStartBytes':first.get('driverHelper',{}).get('rssBytes'),'helperEndBytes':rows[-1].get('driverHelper',{}).get('rssBytes')}
