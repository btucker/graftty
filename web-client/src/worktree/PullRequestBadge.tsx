import type { PRBadge } from '../paneTypes';
import { Icon } from '../theme/Icon';

export function PullRequestBadge({ badge }: { badge: PRBadge }) {
  return (
    <a className="wt-pr" data-state={badge.state} data-checks={badge.checks} href={badge.url} target="_blank" rel="noreferrer">
      <Icon name="pull" size={13} />#{badge.number} {badge.state}
    </a>
  );
}
