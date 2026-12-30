// The page works without this. It adds the filter, and Enter to pick the first match.
const filter = document.getElementById("filter");
const people = [...document.querySelectorAll(".person")];
filter.hidden = people.length < 8;
filter.addEventListener("input", () => {
  const words = filter.value.toLowerCase().split(/\s+/).filter(Boolean);
  let shown = 0;
  for (const person of people) {
    const matches = words.every((word) => person.dataset.search.includes(word));
    person.parentElement.hidden = !matches;
    if (matches) shown += 1;
  }
  document.getElementById("nobody").hidden = shown > 0;
});
filter.addEventListener("keydown", (event) => {
  if (event.key !== "Enter") return;
  event.preventDefault();
  people.find((person) => !person.parentElement.hidden)?.click();
});
if (!filter.hidden) filter.focus();
// Ticking a group means that the choice should count.
document.querySelector(".checks").addEventListener("change", () => {
  document.querySelector("[name=customGroups]").checked = true;
});
