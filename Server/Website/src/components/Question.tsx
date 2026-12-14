import { Plus } from "lucide-react";
import type { ReactNode } from "react";

type QuestionProps = {
  title: string;
  children: ReactNode;
  id?: string;
  open?: boolean;
};

export function Question({ title, children, id, open }: QuestionProps) {
  return (
    <details className="question" id={id} open={open}>
      <summary>{title}<Plus aria-hidden="true" /></summary>
      <div>{children}</div>
    </details>
  );
}
